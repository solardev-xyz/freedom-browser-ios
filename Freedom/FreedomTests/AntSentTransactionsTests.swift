import XCTest
import web3
@testable import Freedom

/// What the bridge keeps about the node's own transactions: the number
/// the next one gets, and what became of a purchase the node gave up on.
@MainActor
final class AntSentTransactionsTests: XCTestCase {
    /// Gnosis with three public servers. A transaction they take is mined
    /// at once if its number is next.
    private final class Chain: @unchecked Sendable {
        enum Sending { case takes, refuses(String), hangs, takesAndHangs, holds }

        private let lock = NSRecursiveLock()
        private(set) var mined: UInt64 = 5
        /// Mined transactions in order, and their receipts' status.
        private(set) var calls: [String] = []
        private var receipts: [String: String] = [:]
        private var creates: Set<String> = []
        private var pool: [UInt64: String] = [:]
        /// Sent to a public server, by anyone.
        private(set) var publicSends: [String] = []
        /// The first server's behaviour, and the others'.
        var sending: [Sending] = [.takes]
        /// How many blocks a server is behind when it is asked for a count.
        var lag: [String: UInt64] = [:]
        var hidesReceipts = false, receiptsFail = false

        func mine(_ raw: String, status: String = "0x1") {
            lock.withLock {
                let transaction = SignedTransactionInspector.fields(rawTransaction: raw)!
                guard transaction.nonce == mined else { return }
                mined += 1
                pool[transaction.nonce] = nil
                calls.append(transaction.selector)
                receipts[transaction.hash] = status
                if transaction.selector == Call.createBatch.selector { creates.insert(transaction.hash) }
            }
        }

        func useNumber() { lock.withLock { mined += 1 } }

        private func take(_ raw: String, host: String) throws -> [String: Any] {
            let transaction = SignedTransactionInspector.fields(rawTransaction: raw)!
            publicSends.append(transaction.hash)
            let index = Int(host.dropFirst().prefix(1))! - 1
            switch sending[min(index, sending.count - 1)] {
            case .refuses(let message): return ["error": ["code": -32000, "message": message]]
            case .hangs: throw URLError(.timedOut)
            case .takesAndHangs: mine(raw); throw URLError(.timedOut)
            case .holds: pool[transaction.nonce] = raw
            case .takes:
                if transaction.nonce < mined { return ["error": ["code": -32000, "message": "nonce too low"]] }
                mine(raw)
            }
            return ["result": transaction.hash]
        }

        var transport: ChainDataRouter.Transport {
            { [self] url, body, _ in
                try lock.withLock {
                    let request = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                    let params = request["params"] as! [Any]
                    let answer: [String: Any]
                    switch request["method"] as! String {
                    case "eth_getTransactionCount":
                        let waiting = params[1] as! String == "pending" ? UInt64(pool.count) : 0
                        answer = ["result": "0x" + String(mined + waiting - (lag[url.host!] ?? 0), radix: 16)]
                    case "eth_getTransactionReceipt":
                        if receiptsFail { answer = ["error": ["code": -32603, "message": "internal error"]]; break }
                        let hash = params[0] as! String
                        let created: [String: Any] = [
                            "address": SwarmStorage.postageStamp,
                            "topics": ["0x9b088e2c89b322a3c1d81515e1c88db3d386d022926f0e2d0b9b5813b7413d58", AntSentTransactionsTests.batch],
                        ]
                        answer = ["result": (hidesReceipts ? nil : receipts[hash]).map {
                            ["transactionHash": hash, "status": $0, "logs": creates.contains(hash) ? [created] : []] as Any
                        } ?? NSNull()]
                    case "eth_sendRawTransaction": answer = try take(params[0] as! String, host: url.host!)
                    default: throw URLError(.unsupportedURL)
                    }
                    return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1].merging(answer) { $1 })
                }
            }
        }
    }

    /// The built-in client: says "sent" whatever becomes of it.
    private final class LightClient: ChainDataSource {
        let chain: Chain
        /// Hands the network nothing (its only peer dropped it).
        var losesPurchases = false
        /// Still starting up.
        var isAvailable = true
        /// Its peers hold purchases without mining them: the fee is too low.
        var peersHold = false
        private(set) var held: [String] = []
        var onSending: (() -> Void)?
        private(set) var numbers: [UInt64] = []
        init(_ chain: Chain) { self.chain = chain }

        let kind = ChainSource.myotis
        let sourceName = "myotis"
        func isAvailable(chainID: Int) -> Bool { isAvailable }
        func serves(method: String, params: [Any], chainID: Int) -> Bool { method == "eth_sendRawTransaction" }
        func result(method: String, params: [Any], chainID: Int) async throws -> Any {
            let raw = params[0] as! String, transaction = SignedTransactionInspector.fields(rawTransaction: raw)!
            numbers.append(transaction.nonce)
            onSending?()
            if peersHold, transaction.isStoragePurchase { held.append(raw) } else if !(losesPurchases && transaction.isStoragePurchase) { chain.mine(raw) }
            return transaction.hash
        }
        func evidenceLabel(chainID: Int) -> String { "light client" }
        func verifiedHead(chainID: Int) -> UInt64? { nil }
    }

    private enum Call: CaseIterable {
        case approve, createBatch, topUp
        var to: String { self == .approve ? AntChainBridge.xbzzToken : SwarmStorage.postageStamp }
        var selector: String {
            switch self {
            case .approve: "095ea7b3"
            case .createBatch: SwarmStorage.selector("createBatch(address,uint256,uint8,uint8,bytes32,bool)")
            case .topUp: SwarmStorage.selector("topUp(bytes32,uint256)")
            }
        }
    }

    nonisolated private static let batch = "0x" + String(repeating: "c7", count: 32)
    private let node = "0x" + String(repeating: "ab", count: 20)
    private var bundle: ChainStackBundle!
    private var chain: Chain!
    private var bridge: AntChainBridge!
    private var clock = Date.now
    private var started = Date.distantPast
    private var keep: [AnyObject] = []

    override func setUp() async throws {
        try await super.setUp()
        bundle = try ChainStackBundle(orderer: { $0 })
        bundle.chainStore.updateRPCURLs(forChainID: 100, ["https://g1.example", "https://g2.example", "https://g3.example"])
        chain = Chain()
        clock = .now
        started = clock
        bridge = AntChainBridge(
            router: ChainDataRouter(registry: bundle.registry, transport: chain.transport),
            sent: AntSentTransactions(now: { [unowned self] in clock })
        )
    }

    // MARK: - Helpers

    private func ask(_ method: String, _ params: [Any]) async throws -> [String: Any] {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
        let answer = await bridge.serve(String(decoding: body, as: UTF8.self))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(answer).utf8)) as? [String: Any])
    }

    private func nextNumber(for address: String? = nil) async throws -> UInt64 {
        let answer = try await ask("eth_getTransactionCount", [address ?? node, "pending"])["result"] as? String
        return try XCTUnwrap(UInt64(XCTUnwrap(answer).dropFirst(2), radix: 16))
    }

    /// `salt` makes two otherwise equal transactions differ, as a batch's
    /// random part does.
    private func transaction(_ call: Call, nonce: UInt64, salt: Int = 0, typed: Bool = false) -> String {
        let target = call.to.web3.hexData!
        let data = call.selector.web3.hexData! + Data(repeating: UInt8(salt), count: 32)
        let (r, s) = (Data([0x01]), Data([0x02])), number = Int(nonce)
        let body = typed
            ? Data([0x02]) + RLP.encode([100, number, 1, 1, 21_000, target, 0, data, [Any](), 0, r, s])!
            : RLP.encode([number, 1, 21_000, target, 0, data, 235, r, s])!
        return "0x" + body.map { String(format: "%02x", $0) }.joined()
    }

    /// One step as Ant takes it: ask for the number, sign, send, wait up to
    /// a minute for the receipt. Returns the transaction and its receipt.
    @discardableResult
    private func step(_ call: Call, waits: Bool = true) async throws -> (raw: String, status: String?) {
        salt += 1
        let raw = transaction(call, nonce: try await nextNumber(), salt: salt)
        let hash = try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: raw)).hash
        guard try await ask("eth_sendRawTransaction", [raw])["result"] as? String == hash, waits else { return (raw, nil) }
        for _ in 0..<12 {
            let receipt = try await ask("eth_getTransactionReceipt", [hash])["result"] as? [String: Any]
            if let receipt { return (raw, receipt["status"] as? String) }
            clock += 5
            await Task.yield()
            try await Task.sleep(for: .milliseconds(2))
        }
        return (raw, nil)
    }
    private var salt = 0

    private struct NoReceipt: LocalizedError { var errorDescription: String? { "no receipt arrived within 60s; it may still be mined" } }

    private func buy() async throws {
        for call in [Call.approve, .createBatch] {
            guard try await step(call).status == "0x1" else { throw NoReceipt() }
        }
    }

    /// A server that didn't answer sits out for a while by the real clock.
    private func serversAreAskedAgain() {
        for host in ["g1", "g2", "g3"] { bundle.registry.markSuccess(url: URL(string: "https://\(host).example")!, chainID: 100) }
    }

    private func outcome() async -> StoragePurchaseOutcome? { await bridge.purchaseOutcome(since: started) }

    private var connected: [String] = []
    private var quotes = 0
    private var onQuote: ((Int) -> Void)?

    /// The node has the money for one plan, until a plan is bought.
    private func quote() -> StorageQuote {
        quotes += 1
        onQuote?(quotes)
        let hasMoney = createdBatches() == 0
        return StorageQuote(
            depth: 20, days: 30, amountPerChunk: "1", totalCostBzz: "1", settlementDepositPlur: "0", settlementDepositBzz: "0",
            capacityBytes: 1, accountBzzDisplay: "9", accountXdai: "1", accountXdaiDisplay: "1", neededBzz: hasMoney ? "0" : "1", neededBzzDisplay: "0",
            swapInput: "0", xdaiRequiredDisplay: "0", xdaiToSendDisplay: hasMoney ? "0" : "0.65", sufficientFunds: hasMoney
        )
    }

    /// The real controller on this bridge.
    private func controller() -> StorageFundingController {
        let controller = StorageFundingController(ffi: StorageFFI(
            quote: { [unowned self] _, _ in quote() }, buy: { [unowned self] _, _, _, _ in try await buy() },
            topupQuote: { [unowned self] _ in quote() }, topup: { _, _ in }, status: { StorageStatus(enabled: true, batchID: nil) },
            settlementDeposit: { throw NoReceipt() }, settlementTopup: { _ in throw NoReceipt() }, deployChequebook: { "" },
            outcome: { [unowned self] start in await bridge.purchaseOutcome(since: start.addingTimeInterval(-1)) },
            connect: { [unowned self] in connected.append($0) }
        ))
        keep.append(controller)
        return controller
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<600 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func createdBatches() -> Int { chain.calls.filter { $0 == Call.createBatch.selector }.count }

    // MARK: - The purchase of 2026-12-25

    /// The approval was mined, the servers then disagreed about the count,
    /// the one asked was behind, and the purchase went out with the
    /// approval's number: sent without an error, and never mined.
    func testThePurchaseAfterAnApprovalDoesntGetItsNumber() async throws {
        let client = LightClient(chain)
        bundle.registry.verifiedSources = [client]
        try await step(.approve)
        for lag: [String: UInt64] in [["g1.example": 1], ["g1.example": 1, "g2.example": 1, "g3.example": 1]] {
            chain.lag = lag
            try await step(.createBatch)
        }
        XCTAssertEqual(client.numbers, [5, 6, 7])
        XCTAssertEqual(createdBatches(), 2)
    }

    /// The light client's only peer dropped it: the same transaction goes
    /// to a public server while Ant still waits.
    func testAPurchaseTheLightClientLostIsSentAgain() async throws {
        let client = LightClient(chain)
        client.losesPurchases = true
        bundle.registry.verifiedSources = [client]
        try await buy()
        XCTAssertEqual(chain.publicSends.count, 1)
        XCTAssertEqual(createdBatches(), 1)
        let became = await outcome()
        XCTAssertEqual(became, .bought(batchID: Self.batch))
    }

    /// Ant gave up while no server answered. When they are back, the first
    /// purchase goes through, and the user never gets to buy another.
    func testAPurchaseGivenUpOnIsFinishedNotRepeated() async throws {
        let client = LightClient(chain)
        client.losesPurchases = true
        bundle.registry.verifiedSources = [client]
        chain.sending = [.hangs]
        let controller = controller()
        await controller.start(.buy(StoragePlan.all[0]))
        await settle { controller.step == .checking }
        XCTAssertEqual(controller.step, .checking)
        await controller.activate()
        await controller.start(.buy(StoragePlan.all[1]))
        clock += 3600
        await controller.lookUp()
        XCTAssertEqual(controller.step, .checking, "however long it takes")
        XCTAssertEqual(createdBatches(), 0)

        chain.sending = [.takes]
        serversAreAskedAgain()
        clock += AntChainBridge.resendAfter
        await controller.lookUp()
        await controller.lookUp()
        XCTAssertEqual(controller.step, .done)
        XCTAssertEqual(connected, [Self.batch])
        XCTAssertEqual(createdBatches(), 1)
        XCTAssertEqual(client.numbers, [5, 6], "nothing else was signed")
    }

    /// Every server turns the purchase down for its fee, but peers of the
    /// light client keep it. The fee falls, and it is mined after the user
    /// was told that nothing was bought: before or after the next tap.
    func testAPurchaseTurnedDownAndMinedLaterIsNotBoughtTwice() async throws {
        for minedAfterTheTap in [false, true] {
            quotes = 0
            chain = Chain()
            bridge = AntChainBridge(
                router: ChainDataRouter(registry: bundle.registry, transport: chain.transport),
                sent: AntSentTransactions(now: { [unowned self] in clock })
            )
            connected = []
            let client = LightClient(chain)
            client.peersHold = true
            bundle.registry.verifiedSources = [client]
            chain.sending = [.refuses("FeeTooLow, EffectivePriorityFeePerGas too low")]
            let controller = controller()
            await controller.start(.buy(StoragePlan.all[0]))
            await settle { controller.error != nil }
            XCTAssertEqual(controller.step, .payment)
            XCTAssertEqual(controller.error, StorageFundingController.notBoughtText)
            let purchase = try XCTUnwrap(client.held.first)

            if minedAfterTheTap {
                client.onSending = { [chain] in chain?.mine(purchase) }
            } else {
                chain.mine(purchase)
            }
            // Another plan is no way around it either, and once the money
            // is spent, nobody is asked for more.
            quotes = 0
            await controller.start(.buy(StoragePlan.all[1]))
            await settle { controller.step == .done || controller.step == .checking }
            XCTAssertEqual(controller.step, .done)
            XCTAssertEqual(connected, [Self.batch])
            XCTAssertEqual(createdBatches(), 1)
            XCTAssertEqual(client.numbers, minedAfterTheTap ? [5, 6, 6] : [5, 6])
            XCTAssertEqual(quotes, minedAfterTheTap ? 1 : 0)
        }
    }

    /// The same while the page asks for more: the first plan took the money.
    func testNobodyIsAskedToPayForAPlanThatWasBought() async throws {
        let client = LightClient(chain)
        client.peersHold = true
        bundle.registry.verifiedSources = [client]
        chain.sending = [.refuses("FeeTooLow, EffectivePriorityFeePerGas too low")]
        let controller = controller()
        onQuote = { [chain] count in if count == 2 { chain!.mine(client.held[0]) } }
        await controller.start(.buy(StoragePlan.all[0]))
        await settle { controller.step == .done }
        XCTAssertEqual(controller.step, .done)
        XCTAssertNil(controller.error)
        XCTAssertEqual(connected, [Self.batch])
        XCTAssertEqual(createdBatches(), 1)
    }

    // MARK: - The next number

    func testNumbersBelongToOneAddressAndAHigherCountStands() async throws {
        try await step(.approve)
        chain.lag = ["g1.example": 1, "g2.example": 1, "g3.example": 1]
        var next = try await nextNumber()
        XCTAssertEqual(next, 6)
        next = try await nextNumber(for: "0x" + String(repeating: "cd", count: 20))
        XCTAssertEqual(next, 5)
        chain.lag = [:]
        chain.useNumber()
        next = try await nextNumber()
        XCTAssertEqual(next, 7)
    }

    func testAnUnconfirmedTransactionDoesntRaiseTheNumber() async throws {
        chain.sending = [.hangs]
        try await step(.approve)
        serversAreAskedAgain()
        let next = try await nextNumber()
        XCTAssertEqual(next, 5, "it may never be mined, and the next one would wait for it forever")
    }

    func testTheChainHasTheSayAgainAfterAWhile() async throws {
        try await step(.approve)
        chain.lag = ["g1.example": 1, "g2.example": 1, "g3.example": 1]
        clock += AntSentTransactions.countFloorLifetime - 1
        var next = try await nextNumber()
        XCTAssertEqual(next, 6)
        clock += 2
        next = try await nextNumber()
        XCTAssertEqual(next, 5)
    }

    // MARK: - What became of a purchase

    func testNothingSentSinceIsNoPurchase() async throws {
        var became = await outcome()
        XCTAssertNil(became)
        chain.sending = [.hangs]
        try await step(.createBatch, waits: false)
        clock += 1
        started = clock
        became = await outcome()
        XCTAssertNil(became, "an earlier attempt's transaction isn't this one's")
    }

    func testAPurchaseMinedAfterAntGaveUpIsBought() async throws {
        for call in [Call.createBatch, .topUp] {
            chain.hidesReceipts = true
            let status = try await step(call).status
            XCTAssertNil(status)
            var became = await outcome()
            XCTAssertEqual(became, .open)
            chain.hidesReceipts = false
            became = await outcome()
            XCTAssertEqual(became, .bought(batchID: call == .createBatch ? Self.batch : nil))
            clock += 1
            started = clock
        }
    }

    /// The chequebook's transactions follow the purchase.
    func testAPurchaseCountsWhateverWasSentAfterIt() async throws {
        try await step(.createBatch)
        chain.sending = [.hangs]
        try await step(.approve, waits: false)
        let became = await outcome()
        XCTAssertEqual(became, .bought(batchID: Self.batch))
    }

    /// Another payment of the node may follow a step that is still out.
    func testEveryStepHasToBeSettled() async throws {
        chain.sending = [.holds]
        let first = try await step(.approve, waits: false).raw
        try await step(.approve, waits: false)
        clock += 3600
        var became = await outcome()
        XCTAssertEqual(became, .open)
        chain.mine(first)
        became = await outcome()
        XCTAssertEqual(became, .open)
    }

    func testAStepMinedLateIsNoPurchase() async throws {
        chain.hidesReceipts = true
        try await step(.approve)
        chain.hidesReceipts = false
        let became = await outcome()
        XCTAssertEqual(became, .notBought)
    }

    func testWhatAntSawItselfIsLeftToItsOwnError() async throws {
        try await step(.approve)
        var became = await outcome()
        XCTAssertNil(became)
        chain.sending = [.holds]
        let purchase = try await step(.createBatch, waits: false).raw
        chain.mine(purchase, status: "0x0")
        _ = try await ask("eth_getTransactionReceipt", [try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: purchase)).hash])
        became = await outcome()
        XCTAssertNil(became, "reverted")
    }

    func testAPurchaseWithAUsedNumberCanNeverBuy() async throws {
        try await step(.approve)
        _ = try await ask("eth_sendRawTransaction", [transaction(.createBatch, nonce: 5)])
        let became = await outcome()
        XCTAssertEqual(became, .notBought)
    }

    func testAUsedNumberWithoutAReceiptIsGivenTime() async throws {
        chain.hidesReceipts = true
        try await step(.createBatch, waits: false)
        var became = await outcome()
        XCTAssertEqual(became, .open, "its own receipt may only be late")
        clock += AntChainBridge.receiptLag
        chain.receiptsFail = true
        became = await outcome()
        XCTAssertEqual(became, .open, "no answer isn't \"no receipt\"")
        chain.receiptsFail = false
        became = await outcome()
        XCTAssertEqual(became, .notBought)
        chain.hidesReceipts = false
        became = await outcome()
        XCTAssertEqual(became, .bought(batchID: Self.batch), "a receipt always has the last word")
    }

    /// Dead only when every server judged it and none has it waiting.
    func testOnlyARefusalByEveryServerEndsIt() async throws {
        chain.sending = [.refuses("insufficient funds for gas * price + value")]
        try await step(.createBatch, waits: false)
        var became = await outcome()
        XCTAssertEqual(became, .open, "too soon to ask again")
        for (sending, expected) in [
            ([.hangs, .refuses("transaction underpriced")], .open),
            ([.refuses("already known")], .open),
            ([.refuses("nonce too low")], .open),
            ([.refuses("upstream timed out")], .open),
            ([.holds], .open),
            ([.refuses("transaction underpriced")], .open),
        ] as [([Chain.Sending], StoragePurchaseOutcome)] {
            chain.sending = sending
            serversAreAskedAgain()
            clock += AntChainBridge.resendAfter
            became = await outcome()
            XCTAssertEqual(became, expected, "\(sending)")
        }
    }

    func testAPurchaseEveryServerTurnsDownIsOver() async throws {
        for message in ["transaction underpriced", "insufficient funds for gas * price + value", "FeeTooLow, EffectivePriorityFeePerGas too low"] {
            chain.sending = [.refuses(message)]
            try await step(.createBatch, waits: false)
            clock += AntChainBridge.resendAfter
            let became = await outcome()
            XCTAssertEqual(became, .notBought, message)
            clock += 1
            started = clock
        }
    }

    /// The first server took it and didn't answer; the second is behind.
    func testARefusalAfterASilentAcceptanceDoesntHideThePurchase() async throws {
        chain.sending = [.takesAndHangs, .refuses("insufficient funds for gas * price + value")]
        try await step(.createBatch, waits: false)
        let became = await outcome()
        XCTAssertEqual(became, .bought(batchID: Self.batch))
    }

    /// A user who lets no public server broadcast keeps it that way, and
    /// a light client that was still starting gets it once it's ready.
    func testWherePublicServersMayNotBroadcastTheLightClientSendsAgain() async throws {
        let client = LightClient(chain)
        client.isAvailable = false
        bundle.registry.verifiedSources = [client]
        var policy = bundle.registry.policy(forChainID: 100)
        policy.broadcastOrder = [.myotis]
        bundle.registry.policyOverrides[100] = policy
        try await step(.createBatch)
        clock += AntChainBridge.resendAfter
        var became = await outcome()
        XCTAssertEqual(became, .open)
        client.isAvailable = true
        clock += AntChainBridge.resendAfter
        _ = await outcome()
        became = await outcome()
        XCTAssertEqual(became, .bought(batchID: Self.batch))
        XCTAssertTrue(chain.publicSends.isEmpty)
    }

    // MARK: - Reading a transaction

    func testFieldsOfLegacyAndTypedTransactions() throws {
        for typed in [false, true] {
            let buy = try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: transaction(.createBatch, nonce: 300, typed: typed)))
            XCTAssertEqual(buy.chainID, 100)
            XCTAssertEqual(buy.nonce, 300)
            XCTAssertEqual(buy.to, SwarmStorage.postageStamp.lowercased())
            XCTAssertTrue(buy.isStoragePurchase)
            let approve = try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: transaction(.approve, nonce: 0, typed: typed)))
            XCTAssertEqual(approve.nonce, 0)
            XCTAssertFalse(approve.isStoragePurchase)
        }
        // EIP-155's own example, signed for chain 1.
        let known = "0xf86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a76400008025a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83"
        let fields = try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: known))
        XCTAssertEqual(fields.nonce, 9)
        XCTAssertEqual(fields.chainID, 1)
        XCTAssertEqual(fields.to, "0x" + String(repeating: "35", count: 20))
        XCTAssertEqual(fields.hash, "0x33469b22e9f636356c4160a87eb19df52b7412e8eac32a4a55ffe88ea8350788")
    }
}
