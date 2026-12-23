import Synchronization
import XCTest
import web3
@testable import Freedom

/// The Swarm node's chain requests, and what it gets for an answer (desktop
/// `ant-chain-bridge.test.js` over ant's FFI transport contract). How a log
/// scan finds its source is `CoreChainTests`'.
@MainActor
final class AntChainBridgeTests: XCTestCase {
    private var bundle: ChainStackBundle!
    private var bridge: AntChainBridge!
    private let sent = Mutex(0)

    private let gnosis = AntChainBridge.chainID

    private var chains: FakeChains { bundle.chains }

    override func setUp() async throws {
        try await super.setUp()
        bundle = try ChainStackBundle()
        bundle.light.isReady = false
        bundle.network = { [weak self] _, _ in
            self?.sent.withLock { $0 += 1 }
            return .init(200, #"{"jsonrpc":"2.0","id":1,"result":"0x01"}"#)
        }
        bridge = AntChainBridge(chains: chains, sender: bundle.rpc.sender)
    }

    // MARK: - Helpers

    private func json(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func request(_ method: String, _ params: [Any] = [], id: Any = 7) -> String {
        json(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func serve(_ raw: String) async throws -> [String: Any] {
        let served = await bridge.serve(raw)
        let response = try XCTUnwrap(served)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private func assertCode(_ raw: String, _ expected: Int, line: UInt = #line) async throws {
        let response = try await serve(raw)
        XCTAssertEqual(error(of: response)?.code, expected, line: line)
    }

    private func error(of response: [String: Any]) -> (code: Int, message: String, data: String?)? {
        guard let error = response["error"] as? [String: Any], let code = error["code"] as? Int else { return nil }
        return (code, error["message"] as? String ?? "", error["data"] as? String)
    }

    /// A signed-looking transaction: real RLP, dummy signature.
    private func signedTransaction(chainID: Int, typed: Bool) -> String {
        let to = Data(repeating: 0x11, count: 20)
        let sig: [Any] = [0, Data([0x01]), Data([0x02])]
        let body: Data
        if typed {
            body = Data([0x02]) + RLP.encode([chainID, 0, 1, 1, 21_000, to, 0, Data(), [Any](), sig[0], sig[1], sig[2]])!
        } else {
            body = RLP.encode([0, 1, 21_000, to, 0, Data(), chainID * 2 + 35, sig[1], sig[2]])!
        }
        return "0x" + body.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Contract

    func testAReadIsAnsweredUnderTheRequestsID() async throws {
        chains.answers["eth_blockNumber"] = ["0x10"]
        let response = try await serve(request("eth_blockNumber", id: "a\"bc"))
        XCTAssertEqual(response["result"] as? String, "0x10")
        XCTAssertEqual(response["id"] as? String, "a\"bc")
        XCTAssertEqual(response["jsonrpc"] as? String, "2.0")
        // It never waits in front of what the user waits for.
        XCTAssertEqual(chains.asked, [ChainAsk(chainID: 100, method: "eth_blockNumber", isBackground: true)])
        for id: Any in [1, 0, 42] {
            let numbered = try await serve(request("eth_blockNumber", id: id))
            XCTAssertEqual(numbered["result"] as? String, "0x10", "id \(id)")
            XCTAssertEqual((numbered["id"] as? NSNumber)?.intValue, (id as? Int))
        }
        try await assertCode(request("eth_blockNumber", id: true), -32600)
        try await assertCode(request("eth_blockNumber", id: 1.5), -32600)
        try await assertCode(request("eth_blockNumber", id: String(repeating: "x", count: 129)), -32600)
    }

    /// Megabytes of logs go through as they are, up to what ant takes.
    func testAnAnswerIsPassedOnAsItIs() async throws {
        let filter: [String: Any] = ["fromBlock": "0x1", "toBlock": "0x2"]
        chains.answers["eth_getLogs"] = [[["data": .string("0x" + String(repeating: "ab", count: 4 << 20))]]]
        let served = await bridge.serve(request("eth_getLogs", [filter]))
        XCTAssertEqual(try XCTUnwrap(served).utf8.count, (8 << 20) + #"{"jsonrpc":"2.0","id":7,"result":[{"data":"0x"}]}"#.utf8.count)
        chains.answers["eth_getLogs"] = [.string(String(repeating: "a", count: 16 << 20))]
        try await assertCode(request("eth_getLogs", [filter]), -32002)
    }

    /// ant v0.5.58+ asks for the chain id before every wallet scan; a
    /// refusal would fail the scan, so the bridge answers it without
    /// routing anything.
    func testAnswersTheChainIDItself() async throws {
        let response = try await serve(request("eth_chainId", [], id: 3))
        XCTAssertEqual(response["result"] as? String, "0x64")
        XCTAssertEqual(response["id"] as? Int, 3)
        XCTAssertEqual(chains.asked, [])
    }

    func testRejectsWhatAntNeverSends() async throws {
        try await assertCode(request("eth_getBlockByNumber", ["latest", false]), -32601)
        try await assertCode(request("web3_clientVersion"), -32601)
        try await assertCode(json(["jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber"]), -32600)
        try await assertCode(json([["jsonrpc": "2.0", "id": 1, "method": "eth_blockNumber", "params": []]]), -32600)
        try await assertCode("{not json", -32700)
        XCTAssertEqual(chains.asked, [])
    }

    func testBroadcastAcceptsOnlySignedGnosisTransactions() async throws {
        try await assertCode(request("eth_sendRawTransaction", [signedTransaction(chainID: 1, typed: true)]), -32602)
        try await assertCode(request("eth_sendRawTransaction", ["0x02c0"]), -32602)
        try await assertCode(request("eth_sendRawTransaction", []), -32602)
        XCTAssertEqual(sent.withLock(\.self), 0)

        for typed in [true, false] {
            let raw = signedTransaction(chainID: gnosis, typed: typed)
            let response = try await serve(request("eth_sendRawTransaction", [raw]))
            XCTAssertEqual(response["result"] as? String, raw.web3.hexData?.web3.keccak256.web3.hexString)
        }
        XCTAssertEqual(sent.withLock(\.self), 2)
        XCTAssertEqual(chains.asked, [])
    }

    /// Ant looks for the transaction then, instead of making another one.
    func testATransactionThatMayBeOutIsReconciled() async throws {
        bundle.light.isReady = true
        bundle.light.broadcast = .uncertain(reason: "no peers")
        let response = try await serve(request("eth_sendRawTransaction", [signedTransaction(chainID: gnosis, typed: true)]))
        let reply = try XCTUnwrap(error(of: response))
        XCTAssertEqual(reply.code, -32002)
        XCTAssertEqual(reply.message, "Broadcast outcome uncertain; reconcile the signed transaction")
        XCTAssertEqual(sent.withLock(\.self), 0)
    }

    func testAServersErrorKeepsItsCodeExceptTheFallbackOne() async throws {
        chains.failures["eth_getTransactionCount"] = ChainFailure(message: "nonce too low", code: -32000)
        let response = try await serve(request("eth_getTransactionCount", ["0x11", "latest"]))
        let reply = try XCTUnwrap(error(of: response))
        XCTAssertEqual(reply.code, -32002, "-32000 would make ant replay the request against its pinned URL")
        XCTAssertEqual(reply.message, "Chain request failed: nonce too low")

        chains.failures["eth_call"] = ChainFailure(message: "execution reverted", code: 3, data: "0x08c379a0")
        let revertResponse = try await serve(request("eth_call", [["to": "0x11", "data": "0x"], "latest"]))
        let revert = try XCTUnwrap(error(of: revertResponse))
        XCTAssertEqual(revert.code, 3)
        XCTAssertEqual(revert.message, "Execution reverted")
        XCTAssertEqual(revert.data, "0x08c379a0")
        for data: JSONValue in ["reason", ["0x08"], .number(8)] {
            chains.failures["eth_call"]?.data = data
            let response = try await serve(request("eth_call", [["to": "0x11", "data": "0x"], "latest"]))
            XCTAssertNil(error(of: response)?.data)
        }
    }

    func testNoAnswerIsAnErrorNeverAnEmptyResult() async throws {
        let response = try await serve(request("eth_getBalance", ["0x11", "latest"]))
        let reply = try XCTUnwrap(error(of: response))
        XCTAssertEqual(reply.code, -32002)
        XCTAssertTrue(reply.message.hasPrefix("Chain request failed"), reply.message)
    }

    func testResponseSanitizesURLs() {
        XCTAssertEqual(AntChainBridge.sanitize("failed https://rpc.example/v1/SECRET; retry\n now"), "failed [url]; retry now")
    }

    // MARK: - eth_getLogs

    /// Only the wallet's own xBZZ transfers may come from one server alone.
    func testWhichScansOneServerMayAnswer() async throws {
        let wallet = "0x" + String(repeating: "0", count: 24) + String(repeating: "11", count: 20)
        let filter: [String: Any] = [
            "address": AntChainBridge.xbzzToken, "topics": [AntChainBridge.transferTopic, wallet],
            "fromBlock": "0x1", "toBlock": "0x20000",
        ]
        chains.answers["eth_getLogs"] = [[]]
        func excluded(_ filter: [String: Any]) async throws -> [ChainSource]? {
            _ = try await serve(request("eth_getLogs", [filter]))
            let ask = try XCTUnwrap(chains.asked.last)
            XCTAssertTrue(ask.isSwarmLogScan && ask.isBackground)
            return ask.excluded
        }
        var seen = try await excluded(filter)
        XCTAssertEqual(seen, [])
        for (member, value) in [
            ("address", "0x" + String(repeating: "22", count: 20)), ("address", [AntChainBridge.xbzzToken]),
            ("topics", [AntChainBridge.transferTopic]), ("topics", [AntChainBridge.transferTopic, NSNull()]),
            ("topics", [wallet, wallet]), ("topics", [AntChainBridge.transferTopic, "0x" + String(repeating: "11", count: 32)]),
            ("toBlock", "latest"), ("fromBlock", NSNull()),
        ] as [(String, Any)] {
            seen = try await excluded(filter.merging([member: value]) { $1 })
            XCTAssertEqual(seen, [.direct], "\(member) \(value)")
        }
    }

    /// Ant halves its window when the text says that it asked for too much,
    /// and must not when only the server is busy.
    func testWhatAntReadsInAFailedScan() {
        func detail(_ message: String, code: Int? = -32005, isTimeout: Bool = false) -> String {
            AntLogScanErrors.detail(message, of: ChainFailure(message: message, code: code, isTimeout: isTimeout))
        }
        for range in ["query exceeds max block range 50000", "query returned more than 10000 results", "limit exceeded"] {
            XCTAssertEqual(detail(range), range)
            XCTAssertTrue(AntLogScanErrors.antShrinksOn(range))
        }
        // A server's throttle in ant's own words for one stays readable.
        XCTAssertEqual(detail("rate limit exceeded"), "rate limit exceeded")
        XCTAssertFalse(AntLogScanErrors.antShrinksOn("rate limit exceeded"))
        for busy in ["daily request quota: limit reached", "capacity exceeded", "too large a queue, throttled"] {
            XCTAssertEqual(detail(busy), "endpoint unavailable")
        }
        XCTAssertEqual(detail("out of range", code: nil), "endpoint unavailable", "not a server's answer")
        XCTAssertEqual(detail("internal error", code: -32603), "internal error")
        XCTAssertEqual(detail("request timed out", code: -32603), "query timeout (request timed out)")
        XCTAssertEqual(detail("took too long", code: nil, isTimeout: true), "query timeout (took too long)")
        XCTAssertEqual(detail("query timeout of 10 s"), "query timeout of 10 s")
        XCTAssertEqual(detail("timed out: too many requests"), "query timeout")
    }

    // MARK: - Signed transaction inspection

    func testInspectorReadsChainIDOnlyFromSignedTransactions() {
        XCTAssertEqual(SignedTransactionInspector.chainID(rawTransaction: signedTransaction(chainID: 100, typed: true)), 100)
        XCTAssertEqual(SignedTransactionInspector.chainID(rawTransaction: signedTransaction(chainID: 1, typed: true)), 1)
        XCTAssertEqual(SignedTransactionInspector.chainID(rawTransaction: signedTransaction(chainID: 100, typed: false)), 100)
        let unsigned = "0x02" + RLP.encode([100, 0, 1, 1, 21_000, Data(repeating: 0x11, count: 20), 0, Data(), [Any]()])!
            .map { String(format: "%02x", $0) }.joined()
        XCTAssertNil(SignedTransactionInspector.chainID(rawTransaction: unsigned))
        XCTAssertNil(SignedTransactionInspector.chainID(rawTransaction: "0x"))
        XCTAssertNil(SignedTransactionInspector.chainID(rawTransaction: "zz"))
    }
}
