import BigInt
@testable import Freedom
import web3
import XCTest

/// The user's own payments, from the form to the history, through the real
/// engine and a node that does as it is told.
@MainActor
final class PaymentsTests: XCTestCase {
    private var phone: ScriptedPhone!
    private var payments: Payments { phone.payments }

    private let coin = Token(chainID: 100, address: nil, symbol: "xDAI", name: "xDAI", decimals: 18, logoAsset: nil)
    private let recipient = EthereumAddress(TestPhrase.second)

    override func setUp() async throws { phone = try await ScriptedPhone() }

    override func tearDown() async throws {
        await phone.end()
        phone = nil
    }

    private func draft(_ amount: BigUInt = 5, of token: Token? = nil) async throws -> PaymentDraft {
        try await payments.draft(amount, of: token ?? coin, to: recipient, from: XCTUnwrap(phone.wallet.activeAccount))
    }

    private func eventually(_ note: String, seconds: Int = 5, line: UInt = #line, _ isSo: () -> Bool) async throws {
        for _ in 0..<(seconds * 20) where !isSo() { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(isSo(), note, line: line)
    }

    private func failure(_ send: () async throws -> SentPayment, line: UInt = #line) async -> PaymentFailure? {
        do {
            let sent = try await send()
            XCTFail("\(sent)", line: line)
        } catch let failure as PaymentFailure {
            return failure
        } catch { XCTFail("\(error)", line: line) }
        return nil
    }

    func testAPaymentFromTheFormToTheHistory() async throws {
        let draft = try await draft()
        XCTAssertEqual(draft.gasLimit, 25_200)
        XCTAssertEqual(draft.fees, .dynamic(maximum: 2_100_000_000, tip: 100_000_000))
        XCTAssertEqual(draft.maxFee, 25_200 * 2_100_000_000)
        XCTAssertEqual([draft.recipient, draft.to, String(draft.amount)], [TestPhrase.second, TestPhrase.second, "5"])
        let verdict = await payments.verdict(on: draft)
        XCTAssertEqual(verdict, FeeVerdict(comparable: true, ratio: "1", above: false, one_endpoint: true))

        // It opens the wallet for it.
        await phone.wallet.lock()
        let sent = try await payments.send(draft, feeIsAgreed: false)
        XCTAssertEqual(phone.wallet.state, .unlocked)
        XCTAssertTrue(sent.isCertain)
        XCTAssertEqual(phone.node.sent.map(ScriptedNode.hash), [sent.hash])
        let row = try XCTUnwrap(payments.history.first)
        XCTAssertEqual(payments.history.count, 1)
        XCTAssertEqual([row.id, row.chainId], [sent.payment_id, 100])
        XCTAssertEqual([row.txHash, row.amount, row.metadata?.symbol, row.asset], [sent.hash, "5", "xDAI", nil])
        XCTAssertEqual([row.fromAddress, row.toAddress], [TestPhrase.address, TestPhrase.second])
        XCTAssertEqual([row.kind], [.wallet])
        XCTAssertEqual(row.status, .pending)
        XCTAssertEqual(payments.waiting.map(\.attention), [.sent])
        XCTAssertEqual(payments.waiting.map(\.nonce), [7])
        XCTAssertFalse(payments.hasUnresolved(ofAccount: draft.account.index, chainID: 100))
        XCTAssertNil(payments.blocker(of: draft.account, chainID: 100))

        // It isn't final, so it comes back.
        try await payments.clearHistory()
        phone.node.change { $0.mined[sent.hash] = true }
        try await eventually("its receipt is seen", seconds: 10) { payments.waiting.isEmpty }
    }

    func testATokenAndAnAccountOfItsOwn() async throws {
        try await phone.wallet.addAccount()
        let contract = EthereumAddress("0xDDAfbb505ad214D7b80b1f830fcCc89B60fb7A83")
        let token = Token(chainID: 100, address: contract, symbol: "USDC", name: "USD Coin", decimals: 6, logoAsset: nil)
        let draft = try await draft(2_500_000, of: token)
        XCTAssertEqual([draft.to, draft.account.address], [contract.toChecksumAddress(), TestPhrase.second])
        XCTAssertEqual(draft.value, 0)
        XCTAssertEqual([draft.recipient, String(draft.amount)], [TestPhrase.second, "2500000"], "what the user is shown")
        _ = try await payments.send(draft, feeIsAgreed: false)
        let row = try XCTUnwrap(payments.history.first)
        XCTAssertEqual([row.asset, row.amount, row.metadata?.symbol], [contract.toChecksumAddress(), "2500000", "USDC"])
        XCTAssertEqual(row.metadata?.decimals, 6)
        XCTAssertEqual([row.fromAddress, row.toAddress], [TestPhrase.second, TestPhrase.second])
    }

    /// The user agrees to a fee far above the usual one by itself.
    func testAnUnusualFee() async throws {
        phone.node.change { ($0.baseFee, $0.tip) = (20_000_000_000, 2_000_000_000) }
        let draft = try await draft()
        phone.node.change { ($0.baseFee, $0.tip) = (1_000_000_000, 100_000_000) }
        let verdict = await payments.verdict(on: draft)
        XCTAssertEqual(verdict?.above, true)
        do {
            _ = try await payments.send(draft, feeIsAgreed: false)
            XCTFail("it is twenty times as much")
        } catch let unusual as UnusualFee {
            XCTAssertEqual(unusual.verdict, verdict)
        }
        XCTAssertEqual(phone.node.sent, [])
        _ = try await payments.send(draft, feeIsAgreed: true)
        XCTAssertEqual(phone.node.sent.count, 1)
    }

    func testOneThatIsRefusedAndSentAgain() async throws {
        phone.node.change { $0.taking = .refuses(code: -32000, "insufficient funds for gas * price + value") }
        let draft = try await draft()
        let refused = await failure { try await payments.send(draft, feeIsAgreed: false) }
        XCTAssertEqual(refused, PaymentFailure(reason: .insufficient_funds, wasRefused: true, mayBeOut: false, isKept: true))
        XCTAssertEqual(payments.history, [], "it isn't one that went out")
        let waiting = try XCTUnwrap(payments.waiting.first)
        XCTAssertEqual(waiting.attention, .refused)
        XCTAssertTrue(waiting.may.contains(.again))
        XCTAssertEqual(payments.blocker(of: draft.account, chainID: 100), waiting)
        XCTAssertTrue(WalletActivityFormatting.title(waiting, nil, chain: nil).hasPrefix("Payment of "), "it wasn't sent")

        phone.node.change { $0.taking = .takes }
        let sent = try await payments.sendAgain(waiting)
        XCTAssertTrue(sent.isCertain)
        XCTAssertEqual(Set(phone.node.sent).count, 1, "the same payment")
        XCTAssertEqual(payments.waiting.map(\.attention), [.sent])
        XCTAssertEqual(payments.history.map(\.txHash), [sent.hash])
    }

    /// The node broke off, and may have it all the same.
    func testOneThatNobodyKnowsOf() async throws {
        phone.node.change { $0.taking = .breaksOff }
        let draft = try await draft()
        let sent = try await payments.send(draft, feeIsAgreed: false)
        XCTAssertFalse(sent.isCertain)
        XCTAssertTrue(payments.hasUnresolved(ofAccount: draft.account.index, chainID: 100))
        XCTAssertEqual(payments.history.map(\.status), [.pending])
        let waiting = try XCTUnwrap(payments.waiting.first)
        XCTAssertEqual(waiting.attention, .uncertain)

        // Higher fees take its place, at the same nonce.
        phone.node.change { $0.taking = .takes }
        let fees = try await payments.higherFees(for: waiting)
        XCTAssertGreaterThanOrEqual(fees.maximum, draft.fees.maximum * 110 / 100)
        let replaced = try await payments.replace(waiting, paying: fees, feeIsAgreed: false)
        XCTAssertNotEqual(replaced.hash, sent.hash)
        XCTAssertEqual([replaced.intent_id, replaced.payment_id.map(String.init)], [sent.intent_id, sent.payment_id.map(String.init)])
        XCTAssertEqual(payments.waiting.map(\.nonce), [7])
        XCTAssertEqual(payments.history.map(\.txHash), [replaced.hash])
    }

    /// The engine ends while the node has it and hasn't said so.
    func testOneWhoseAnswerIsLost() async throws {
        phone.node.change { $0.taking = .keepsQuiet }
        let draft = try await draft()
        let sending = Task { try await payments.send(draft, feeIsAgreed: false) }
        try await eventually("the node has it") { phone.node.sent.count == 1 }
        await (try phone.runtime.run()).session.close()
        do {
            let sent = try await sending.value
            XCTFail("\(sent)")
        } catch is PaymentLost {} catch { XCTFail("\(error)") }
        // The next engine finds it.
        XCTAssertEqual(payments.waiting.map(\.hash), phone.node.sent.prefix(1).map(ScriptedNode.hash))
        XCTAssertEqual(payments.waiting.map(\.nonce), [7])
    }

    func testWithoutANetwork() async throws {
        let draft = try await draft()
        phone.node.change { $0.isGone = true }
        let failure = await failure { try await payments.send(draft, feeIsAgreed: false) }
        XCTAssertEqual(failure, PaymentFailure(reason: .provider, wasRefused: false, mayBeOut: false, isKept: false))
        XCTAssertEqual(payments.waiting, [], "it was never signed")
        do {
            _ = try await self.draft()
            XCTFail("nobody can say what it takes")
        } catch is ChainFailure {}
    }
}
