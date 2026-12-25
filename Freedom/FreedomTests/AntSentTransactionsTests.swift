import XCTest
import web3
@testable import Freedom

/// What the bridge keeps about the node's own transactions: the number
/// the next one gets, and what became of a purchase the node gave up on.
@MainActor
final class AntSentTransactionsTests: XCTestCase {
    /// A chain as its servers tell it, by host where they differ.
    private final class Chain: @unchecked Sendable {
        private let lock = NSLock()
        private var _mined: UInt64 = 5
        private var _waiting: UInt64?
        private var _behind: [String: UInt64] = [:]
        private var _receipts: [String: String] = [:]
        private var _creates: Set<String> = []
        private var _refusal: String?
        private var _silent = false

        var mined: UInt64 { get { lock.withLock { _mined } } set { lock.withLock { _mined = newValue } } }
        /// The count with what waits in the pool; the mined one if unset.
        var waiting: UInt64? { get { lock.withLock { _waiting } } set { lock.withLock { _waiting = newValue } } }
        /// Servers that still give an older count.
        var behind: [String: UInt64] { get { lock.withLock { _behind } } set { lock.withLock { _behind = newValue } } }
        /// Hash to receipt status.
        var receipts: [String: String] { get { lock.withLock { _receipts } } set { lock.withLock { _receipts = newValue } } }
        /// Transactions whose receipt has a new plan.
        var creates: Set<String> { get { lock.withLock { _creates } } set { lock.withLock { _creates = newValue } } }
        var refusal: String? { get { lock.withLock { _refusal } } set { lock.withLock { _refusal = newValue } } }
        /// Takes a transaction and never answers.
        var silent: Bool { get { lock.withLock { _silent } } set { lock.withLock { _silent = newValue } } }

        var transport: ChainDataRouter.Transport {
            { [self] url, body, _ in
                let request = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                let params = request["params"] as! [Any]
                let answer: [String: Any]
                switch request["method"] as! String {
                case "eth_getTransactionCount":
                    let count = behind[url.host!] ?? (params[1] as! String == "pending" ? waiting ?? mined : mined)
                    answer = ["result": "0x" + String(count, radix: 16)]
                case "eth_getTransactionReceipt":
                    let hash = params[0] as! String
                    let created: [String: Any] = [
                        "address": SwarmStorage.postageStamp,
                        "topics": ["0x9b088e2c89b322a3c1d81515e1c88db3d386d022926f0e2d0b9b5813b7413d58", "0x" + String(repeating: "c7", count: 32)],
                    ]
                    answer = ["result": receipts[hash].map {
                        ["transactionHash": hash, "status": $0, "logs": creates.contains(hash) ? [created] : []] as Any
                    } ?? NSNull()]
                case "eth_sendRawTransaction":
                    if silent { throw URLError(.timedOut) }
                    if let refusal {
                        answer = ["error": ["code": -32000, "message": refusal]]
                    } else {
                        answer = ["result": SignedTransactionInspector.fields(rawTransaction: params[0] as! String)!.hash]
                    }
                default: throw URLError(.unsupportedURL)
                }
                return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1].merging(answer) { $1 })
            }
        }
    }

    private enum Call { case approve, createBatch, topUp }

    private var bundle: ChainStackBundle!
    private var chain: Chain!
    private var bridge: AntChainBridge!
    private var clock = Date.now
    private let node = "0x" + String(repeating: "ab", count: 20)

    override func setUp() async throws {
        try await super.setUp()
        bundle = try ChainStackBundle(orderer: { $0 })
        bundle.chainStore.updateRPCURLs(forChainID: 100, ["https://g1.example", "https://g2.example", "https://g3.example"])
        chain = Chain()
        clock = .now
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

    private func nextNumber() async throws -> String? {
        try await ask("eth_getTransactionCount", [node, "pending"])["result"] as? String
    }

    private func transaction(_ call: Call, nonce: Int, typed: Bool = false) -> String {
        let to: String, function: String
        switch call {
        case .approve: (to, function) = (AntChainBridge.xbzzToken, "approve(address,uint256)")
        case .createBatch: (to, function) = (SwarmStorage.postageStamp, "createBatch(address,uint256,uint8,uint8,bytes32,bool)")
        case .topUp: (to, function) = (SwarmStorage.postageStamp, "topUp(bytes32,uint256)")
        }
        let target = to.web3.hexData!, data = (SwarmStorage.selector(function) + String(repeating: "00", count: 32)).web3.hexData!
        let (r, s) = (Data([0x01]), Data([0x02]))
        let body = typed
            ? Data([0x02]) + RLP.encode([100, nonce, 1, 1, 21_000, target, 0, data, [Any](), 0, r, s])!
            : RLP.encode([nonce, 1, 21_000, target, 0, data, 235, r, s])!
        return "0x" + body.map { String(format: "%02x", $0) }.joined()
    }

    /// Sends it as the node does, asking for its count first, and returns
    /// its hash.
    @discardableResult
    private func send(_ call: Call, nonce: Int) async throws -> String {
        _ = try await nextNumber()
        let raw = transaction(call, nonce: nonce)
        _ = try await ask("eth_sendRawTransaction", [raw])
        return try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: raw)).hash
    }

    private func receipt(_ hash: String) async throws { _ = try await ask("eth_getTransactionReceipt", [hash]) }

    // MARK: - The next number

    /// 2026-12-25 on a phone: the approval was mined, the servers then
    /// disagreed about the count, the one asked was behind, and the
    /// purchase went out with the approval's number.
    func testAServerThatIsBehindDoesntHandOutAUsedNumber() async throws {
        let approval = try await send(.approve, nonce: 5)
        chain.receipts[approval] = "0x1"
        chain.mined = 6
        try await receipt(approval)
        let stranger = try await ask("eth_getTransactionCount", ["0x" + String(repeating: "cd", count: 20), "pending"])
        chain.mined = 2
        XCTAssertEqual(stranger["result"] as? String, "0x6")
        let other = try await ask("eth_getTransactionCount", ["0x" + String(repeating: "cd", count: 20), "pending"])
        XCTAssertEqual(other["result"] as? String, "0x2", "the numbers belong to one address")
        chain.mined = 6

        chain.behind = ["g1.example": 5]
        var next = try await nextNumber()
        XCTAssertEqual(next, "0x6")
        chain.behind = ["g1.example": 5, "g2.example": 5, "g3.example": 5]
        next = try await nextNumber()
        XCTAssertEqual(next, "0x6", "even if all are behind")

        chain.behind = [:]
        chain.waiting = 8
        next = try await nextNumber()
        XCTAssertEqual(next, "0x8", "a higher count stands")
    }

    func testAnUnconfirmedTransactionDoesntRaiseTheNumber() async throws {
        let approval = try await send(.approve, nonce: 5)
        try await receipt(approval)
        let next = try await nextNumber()
        XCTAssertEqual(next, "0x5", "it may never be mined, and the next one would wait for it forever")
    }

    func testTheChainHasTheSayAgainAfterAWhile() async throws {
        let approval = try await send(.approve, nonce: 5)
        chain.receipts[approval] = "0x1"
        try await receipt(approval)
        clock += AntSentTransactions.countFloorLifetime - 1
        var next = try await nextNumber()
        XCTAssertEqual(next, "0x6")
        clock += 2
        next = try await nextNumber()
        XCTAssertEqual(next, "0x5")
    }

    // MARK: - What became of a purchase

    private func outcome() async -> StoragePurchaseOutcome? { await bridge.purchaseOutcome(since: started) }
    private var started = Date.distantPast

    func testNothingSentIsNoPurchase() async throws {
        let before = await outcome()
        XCTAssertNil(before)
        try await send(.createBatch, nonce: 5)
        clock += 1
        started = clock
        let later = await outcome()
        XCTAssertNil(later, "an earlier attempt's transaction isn't this one's")
    }

    func testAPurchaseMinedLateIsBought() async throws {
        for call in [Call.createBatch, .topUp] {
            let purchase = try await send(call, nonce: Int(chain.mined))
            var became = await outcome()
            XCTAssertEqual(became, .open)
            chain.receipts[purchase] = "0x1"
            if call == .createBatch { chain.creates = [purchase] }
            chain.mined += 1
            became = await outcome()
            XCTAssertEqual(became, .bought(batchID: call == .createBatch ? "0x" + String(repeating: "c7", count: 32) : nil))
            clock += 1
            started = clock
        }
    }

    /// The chequebook's transactions follow the purchase.
    func testAPurchaseCountsWhateverWasSentAfterIt() async throws {
        let purchase = try await send(.createBatch, nonce: 5)
        chain.receipts[purchase] = "0x1"
        chain.mined = 6
        try await receipt(purchase)
        try await send(.approve, nonce: 6)
        let became = await outcome()
        XCTAssertEqual(became, .bought(batchID: nil))
    }

    func testAMinedApprovalIsNoPurchaseAndARevertedOneNeither() async throws {
        let approval = try await send(.approve, nonce: 5)
        var became = await outcome()
        XCTAssertEqual(became, .open, "a step before it that is still out holds the next try too")
        chain.receipts[approval] = "0x1"
        became = await outcome()
        XCTAssertNil(became, "the node's own error says what went wrong")
        let purchase = try await send(.createBatch, nonce: 6)
        chain.receipts[purchase] = "0x0"
        became = await outcome()
        XCTAssertNil(became)
    }

    func testAPurchaseWithAUsedNumberCanNeverBuy() async throws {
        let approval = try await send(.approve, nonce: 5)
        chain.receipts[approval] = "0x1"
        try await receipt(approval)
        try await send(.createBatch, nonce: 5)
        let became = await outcome()
        XCTAssertEqual(became, .notBought)
    }

    func testAUsedNumberWithoutAReceiptIsGivenTime() async throws {
        let purchase = try await send(.createBatch, nonce: 5)
        chain.mined = 6
        var became = await outcome()
        XCTAssertEqual(became, .open, "its own receipt may only be late")
        clock += AntChainBridge.receiptLag - 1
        became = await outcome()
        XCTAssertEqual(became, .open)
        clock += 1
        became = await outcome()
        XCTAssertEqual(became, .notBought)
        chain.receipts[purchase] = "0x1"
        became = await outcome()
        XCTAssertEqual(became, .bought(batchID: nil), "a receipt always has the last word")
    }

    func testAPurchaseNoServerKnowsIsLostOnlyAfterAWhile() async throws {
        try await send(.createBatch, nonce: 5)
        clock += AntChainBridge.lostAfter - 1
        var became = await outcome()
        XCTAssertEqual(became, .open)
        clock += 1
        chain.waiting = 6
        became = await outcome()
        XCTAssertEqual(became, .open, "a server has it waiting")
        chain.waiting = nil
        became = await outcome()
        XCTAssertEqual(became, .notBought)
    }

    func testARefusedPurchaseIsNotOutButAnUnansweredOneMayBe() async throws {
        chain.refusal = "transaction underpriced"
        try await send(.createBatch, nonce: 5)
        var became = await outcome()
        XCTAssertNil(became)
        for message in ["already known", "nonce too low"] {
            chain.refusal = message
            try await send(.createBatch, nonce: 5)
            became = await outcome()
            XCTAssertEqual(became, .open, message)
        }
        chain.silent = true
        clock += 1
        started = clock
        try await send(.createBatch, nonce: 5)
        became = await outcome()
        XCTAssertEqual(became, .open)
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
        // The hash and call of a transaction ethers signed (EIP-155's own example, on chain 1).
        let known = "0xf86c098504a817c800825208943535353535353535353535353535353535353535880de0b6b3a76400008025a028ef61340bd939bc2195fe537567866003e1a15d3c71ff63e1590620aa636276a067cbe9d8997f761aecb703304b3800ccf555c9f3dc64214b297fb1966a3b6d83"
        let fields = try XCTUnwrap(SignedTransactionInspector.fields(rawTransaction: known))
        XCTAssertEqual(fields.nonce, 9)
        XCTAssertEqual(fields.chainID, 1)
        XCTAssertEqual(fields.to, "0x" + String(repeating: "35", count: 20))
        XCTAssertEqual(fields.hash, "0x33469b22e9f636356c4160a87eb19df52b7412e8eac32a4a55ffe88ea8350788")
    }
}
