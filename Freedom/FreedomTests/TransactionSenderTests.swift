import Synchronization
import web3
import XCTest
@testable import Freedom

/// How a signed transaction gets out: by the ways the user's settings allow,
/// in their order, and never a second time once nobody can say whether it
/// went.
@MainActor
final class TransactionSenderTests: XCTestCase {
    private var stack: ChainStackBundle!
    /// By host.
    private let servers = Mutex<[String: StubHTTP.Answer]>([:])
    private let asked = Mutex<[String]>([])

    private let raw = "0x02f8aa"
    private var txHash: String { raw.web3.hexData!.web3.keccak256.web3.hexString }

    override func setUp() async throws {
        stack = try ChainStackBundle()
        stack.chainStore.updateRPCURLs(forChainID: 100, ["https://a.example", "https://b.example"])
        stack.network = { [weak self] request, _ in
            let host = request.url!.host()!
            self?.asked.withLock { $0.append(host) }
            return self?.servers.withLock { $0[host] }
        }
        stack.light.isReady = false
    }

    private func answer(_ host: String, _ body: String, status: Int = 200) {
        servers.withLock { $0[host] = .init(status, body) }
    }

    private static func refusal(_ code: Int, _ message: String) -> String {
        #"{"jsonrpc":"2.0","id":1,"error":{"code":\#(code),"message":"\#(message)"}}"#
    }

    private static let taken = #"{"jsonrpc":"2.0","id":1,"result":"0x01"}"#

    /// The hash, or why not.
    private func send() async -> Result<String, any Error> {
        do { return .success(try await stack.rpc.sendRawTransaction(rawHex: raw, on: .gnosis)) } catch { return .failure(error) }
    }

    private func assertSent(line: UInt = #line) async {
        switch await send() {
        case .success(let sent): XCTAssertEqual(sent, txHash, line: line)
        case .failure(let error): XCTFail("\(error)", line: line)
        }
    }

    private func assertUncertain(line: UInt = #line) async {
        guard case .failure(let error) = await send(), let uncertain = error as? TransactionSender.Uncertain else {
            return XCTFail("certain", line: line)
        }
        XCTAssertEqual(uncertain.hash, txHash, line: line)
    }

    private func assertRefused(_ code: Int?, _ message: String, line: UInt = #line) async {
        guard case .failure(let error) = await send(), let refusal = error as? ChainFailure else {
            return XCTFail("not refused", line: line)
        }
        XCTAssertEqual(refusal.code, code, line: line)
        XCTAssertEqual(refusal.message, message, line: line)
    }

    private var hosts: [String] { asked.withLock(\.self) }

    // MARK: - The light client

    func testTheLightClientSendsFirst() async {
        stack.light.isReady = true
        stack.light.broadcast = .sent(hash: txHash)
        await assertSent()
        XCTAssertEqual(stack.light.sent, [raw])
        XCTAssertEqual(hosts, [])
    }

    /// Its peers may have it, so nobody else gets it.
    func testWhatTheLightClientCannotSayIsTheEnd() async {
        answer("a.example", Self.taken)
        stack.light.isReady = true
        stack.light.broadcast = .uncertain(reason: "no peers accepted the transaction")
        await assertUncertain()
        stack.light.broadcast = .refused(code: -32000, reason: "nonce too low")
        await assertRefused(-32000, "nonce too low")
        XCTAssertEqual(hosts, [])
    }

    func testAServerSendsWhereTheLightClientDoesNot() async {
        answer("a.example", Self.taken)
        await assertSent()
        XCTAssertEqual(stack.light.sent, [], "not ready")

        stack.light.isReady = true
        stack.light.broadcast = .notRunning
        await assertSent()
        XCTAssertEqual(stack.light.sent, [raw])

        stack.settings.setMyotisNetworkEnabled(.gnosis, false)
        await assertSent()
        stack.settings.setMyotisNetworkEnabled(.gnosis, true)
        var policy = stack.chainStore.policy(forChainID: 100)
        policy.broadcastOrder = [.direct]
        stack.chainStore.updatePolicy(forChainID: 100, policy)
        await assertSent()
        XCTAssertEqual(stack.light.sent, [raw], "switched off, then not among the ways")
        XCTAssertEqual(hosts, Array(repeating: "a.example", count: 4))
    }

    // MARK: - The servers

    func testTheNextServerIsAskedWhenOneIsNotThere() async {
        answer("b.example", Self.taken)
        await assertSent()
        XCTAssertEqual(hosts, ["a.example", "b.example"])
        // One that turns requests away hasn't looked at it.
        answer("a.example", "slow down", status: 429)
        await assertSent()
    }

    func testAServerThatHadItBeforeHasSentIt() async {
        answer("a.example", Self.refusal(-32000, "nonce too low"))
        answer("b.example", Self.refusal(-32000, "already known"))
        await assertSent()
    }

    func testARefusalKeepsItsCode() async {
        answer("a.example", Self.refusal(-32005, "limit exceeded"))
        answer("b.example", Self.refusal(-32000, "nonce too low"))
        await assertRefused(-32000, "nonce too low")
        XCTAssertEqual(hosts, ["a.example", "b.example"])
        servers.withLock { $0 = [:] }
        await assertRefused(nil, "None of the chain's servers could be reached")
    }

    /// It may have passed it on before it broke. That another server refused
    /// it proves nothing: it may know it from the first.
    func testAServerThatBreaksOverIt() async {
        answer("b.example", Self.refusal(-32000, "nonce too low"))
        answer("a.example", "oops", status: 502)
        await assertUncertain()
        answer("a.example", "<html>")
        await assertUncertain()
        answer("a.example", #"{"jsonrpc":"2.0","id":1}"#)
        await assertUncertain()
        answer("b.example", Self.taken)
        await assertSent()
    }

    func testOnlyATransactionIsSent() async {
        for raw in ["", "0x", "0xzz", "hello"] {
            do {
                _ = try await stack.rpc.sendRawTransaction(rawHex: raw, on: .gnosis)
                XCTFail("sent \(raw)")
            } catch { XCTAssertEqual((error as? ChainFailure)?.code, -32602, raw) }
        }
        XCTAssertEqual(hosts, [])
    }
}
