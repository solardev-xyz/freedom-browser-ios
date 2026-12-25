@testable import CoreKit
@testable import Freedom
import MyotisKit
import Synchronization
import web3
import XCTest

/// Chain data through the real engine: what the app tells it, and what it
/// makes of the answers. How the engine weighs its sources is its own tests'
/// business, and `ChainReplayTests`'.
@MainActor
final class CoreChainTests: XCTestCase {
    private var stack: ChainStackBundle!
    private var chain: CoreChain!
    private var runtime: CoreRuntime!
    private var profile: URL!
    private let prover = ScriptedProver()
    private let servers = Servers()

    private var light: ScriptedLightClient { stack.light }

    override func setUp() async throws {
        stack = try ChainStackBundle()
        light.isReady = false
        profile = .temporaryDirectory.appending(path: "chain-\(UUID().uuidString)")
        let shell = CoreShell(
            settings: stack.settings, myotis: light, prover: prover,
            http: StubHTTP.client { [servers] in await servers.answer($0, $1) }
        )
        runtime = CoreRuntime(shell: shell, root: profile)
        chain = make()
    }

    override func tearDown() async throws {
        await (try? runtime.run())?.session.close()
        try? FileManager.default.removeItem(at: profile)
    }

    private func make(deadline: Duration = .seconds(30)) -> CoreChain {
        CoreChain(
            runtime: runtime,
            setups: Derived { [stack] in ChainSetup.all(in: stack!.chainStore, stack!.settings) },
            myotis: light, deadline: deadline
        )
    }

    /// Gnosis from these servers, asked in this order.
    private func use(_ urls: [String], _ order: [ChainSource] = [.direct], timeoutMs: Int = 5000) {
        stack.chainStore.updateRPCURLs(forChainID: 100, urls)
        var policy = stack.chainStore.policy(forChainID: 100)
        (policy.readOrder, policy.quorumTimeoutMs) = (order, timeoutMs)
        stack.chainStore.updatePolicy(forChainID: 100, policy)
    }

    private static let balance = ChainAsk(chainID: 100, method: "eth_getBalance", params: ["0xabc", "latest"])

    private func read(_ ask: ChainAsk = balance) async throws -> (JSONValue?, ChainAnswer) {
        let answer = try await chain.read(ask)
        return (JSONValue(text: String(decoding: answer.json, as: UTF8.self)), answer)
    }

    private func failure(_ ask: ChainAsk = balance) async -> ChainFailure? {
        do {
            let (value, _) = try await read(ask)
            XCTFail("answered \(String(describing: value))")
            return nil
        } catch { return error as? ChainFailure }
    }

    // MARK: - Sources

    func testTheNextServerIsAskedWhenOneIsNotThere() async throws {
        use(["https://a.example", "https://b.example"])
        servers["b.example"] = .result("0x2a")
        let (value, answer) = try await read()
        XCTAssertEqual(value, "0x2a")
        XCTAssertEqual(answer.source, .direct)
        XCTAssertFalse(answer.isVerified)
        XCTAssertEqual(servers.asked.map(\.host), ["a.example", "b.example"])
        XCTAssertEqual(servers.asked.last?.body["method"], "eth_getBalance")
        XCTAssertEqual(servers.asked.last?.body["params"], ["0xabc", "latest"])
    }

    /// Its reason goes to whoever asked, with its code.
    func testWhatAContractSaysInsteadOfAnAnswer() async throws {
        for order in [[ChainSource.direct], [.quorum, .direct]] {
            use(["https://a.example", "https://b.example"], order)
            for host in ["a.example", "b.example"] {
                servers[host] = .error(3, "execution reverted", data: "0x08c379a0")
            }
            let call = ChainAsk(chainID: 100, method: "eth_call", params: [["to": "0xdef", "data": "0x"], "latest"])
            let revert = await failure(call)
            XCTAssertEqual(revert?.code, 3)
            XCTAssertEqual(revert?.data, "0x08c379a0")
            XCTAssertEqual(revert?.message, "execution reverted")

            for host in ["a.example", "b.example"] {
                servers[host] = .error(-32000, "err: insufficient funds for gas * price + value")
            }
            let estimate = await failure(ChainAsk(chainID: 100, method: "eth_estimateGas", params: [["to": "0xdef"]]))
            XCTAssertEqual(estimate?.isInsufficientFunds, true, "\(order) \(String(describing: estimate))")
        }
    }

    func testServersThatAgreeVouchForIt() async throws {
        use(["https://a.example", "https://b.example", "https://c.example"], [.quorum, .direct])
        for host in ["a.example", "b.example"] { servers[host] = .result("0x2a") }
        servers["c.example"] = .result("0x2b")
        let (value, answer) = try await read()
        XCTAssertEqual(value, "0x2a")
        XCTAssertEqual(answer.source, .quorum)
        XCTAssertTrue(answer.isVerified)
    }

    /// The engine has to hear that the light client is ready, and that it
    /// isn't any more.
    func testTheLightClientAnswersWhileItIsReady() async throws {
        use(["https://a.example"], [.myotis, .direct])
        servers["a.example"] = .result("0x01")
        light.answer = #"{"verifyMethod":"headerChain","exists":true,"balanceWei":"42","nonce":3,"blockNumber":7}"#
        var (value, answer) = try await read()
        XCTAssertEqual(value, "0x01")
        light.isReady = true
        (value, answer) = try await read()
        XCTAssertEqual(value, "0x2a")
        XCTAssertEqual(answer.source, .myotis)
        XCTAssertTrue(answer.isVerified)
        XCTAssertEqual(light.reads, [.account(address: "0xabc")])
        stack.settings.setMyotisNetworkEnabled(.gnosis, false)
        (value, answer) = try await read()
        XCTAssertEqual(answer.source, .direct, "switched off")
        stack.settings.setMyotisNetworkEnabled(.gnosis, true)
        light.isReady = false
        (value, answer) = try await read()
        XCTAssertEqual(answer.source, .direct)
        XCTAssertEqual(light.reads.count, 1)
    }

    func testTheProverAnswers() async throws {
        use(["https://a.example"], [.colibri, .direct])
        servers["a.example"] = .result("0x01")
        prover.outcome = .success(Data(#""0x2a""#.utf8))
        let (value, answer) = try await read()
        XCTAssertEqual(value, "0x2a")
        XCTAssertEqual(answer.source, .colibri)
        XCTAssertTrue(answer.isVerified)
        XCTAssertEqual(prover.asked, [#"100 eth_getBalance ["0xabc","latest"]"#])
    }

    func testNothingIsAnAnswerToo() async throws {
        use(["https://a.example"])
        servers["a.example"] = .result(.null)
        let (value, answer) = try await read(ChainAsk(chainID: 100, method: "eth_getTransactionReceipt", params: ["0xaa"]))
        XCTAssertEqual(value, .null)
        XCTAssertTrue(answer.isNull)
        let unknown = await failure(ChainAsk(chainID: 424_242, method: "eth_blockNumber"))
        XCTAssertNotNil(unknown)
    }

    // MARK: - Changes and ends

    /// A read that a change overtook is made again, on the new settings.
    func testAChangeOvertakesARead() async throws {
        use(["https://a.example"])
        let asked = expectation(description: "the old server was asked")
        servers.whenAsked = { host in
            guard host == "a.example" else { return }
            asked.fulfill()
            try? await Task.sleep(for: .seconds(20))
        }
        servers["b.example"] = .result("0x2b")
        async let first = read()
        await fulfillment(of: [asked], timeout: 10)
        use(["https://b.example"])
        // Someone else's read tells the engine.
        let (value, _) = try await read()
        XCTAssertEqual(value, "0x2b")
        let (overtaken, _) = try await first
        XCTAssertEqual(overtaken, "0x2b")
    }

    /// Nobody else asks, and still the read goes on to no server that was
    /// taken out meanwhile.
    func testAServerThatWasTakenOutIsNotAsked() async throws {
        use(["https://a.example", "https://b.example"])
        let asked = expectation(description: "asked")
        servers.whenAsked = { host in
            guard host == "a.example" else { return }
            asked.fulfill()
            try? await Task.sleep(for: .milliseconds(300))
        }
        servers["b.example"] = .result("0x2b")
        servers["c.example"] = .result("0x2c")
        async let answer = read()
        await fulfillment(of: [asked], timeout: 10)
        use(["https://c.example"])
        let (value, _) = try await answer
        XCTAssertEqual(value, "0x2c")
        XCTAssertEqual(servers.asked.map(\.host), ["a.example", "c.example"])
    }

    func testAChainThatWasDeletedMeanwhile() async throws {
        try stack.chainStore.addChain(
            id: 55_555, displayName: "Mock", nativeName: "Mock", nativeSymbol: "M", nativeDecimals: 18,
            explorerBase: "https://explorer.example", pollIntervalSeconds: 30, rpcURLs: ["https://a.example"]
        )
        servers["a.example"] = .result("0x2a")
        let asked = expectation(description: "asked")
        servers.whenAsked = { _ in
            asked.fulfill()
            try? await Task.sleep(for: .milliseconds(300))
        }
        let late = Task { await failure(ChainAsk(chainID: 55_555, method: "eth_blockNumber")) }
        await fulfillment(of: [asked], timeout: 10)
        stack.chainStore.deleteChain(id: 55_555)
        let end = await late.value
        XCTAssertNotNil(end)
        XCTAssertNil(end?.code)
    }

    /// The engine isn't told again what it knows.
    func testOnlyChangesAreTold() async throws {
        use(["https://a.example"])
        servers["a.example"] = .result("0x01")
        _ = try await read()
        let endpoints = try await runtime.run().endpoints
        let before = try XCTUnwrap(endpoints.generation(ofChain: 100))
        _ = try await read()
        stack.chainStore.updateRPCURLs(forChainID: 1, ["https://main.example"])
        _ = try await read()
        XCTAssertEqual(endpoints.generation(ofChain: 100), before, "the other chain's change isn't its own")
        XCTAssertGreaterThan(try XCTUnwrap(endpoints.generation(ofChain: 1)), before)
    }

    func testAReadEndsWithItsTime() async throws {
        use(["https://a.example"])
        servers.whenAsked = { _ in try? await Task.sleep(for: .seconds(20)) }
        chain = make(deadline: .milliseconds(400))
        let start = ContinuousClock.now
        let late = await failure()
        XCTAssertEqual(late?.isTimeout, true, "\(String(describing: late))")
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }

    func testAReadNobodyWaitsForEndsAtTheServer() async throws {
        use(["https://a.example"])
        let (asked, ended) = (expectation(description: "asked"), expectation(description: "ended"))
        servers.whenAsked = { _ in
            asked.fulfill()
            try? await Task.sleep(for: .seconds(20))
            if Task.isCancelled { ended.fulfill() }
        }
        let task = Task { try await chain.read(Self.balance) }
        await fulfillment(of: [asked], timeout: 10)
        task.cancel()
        await fulfillment(of: [ended], timeout: 5)
        do {
            _ = try await task.value
            XCTFail("answered")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    // MARK: - Fees

    func testFees() async throws {
        use(["https://a.example"])
        servers.answers = { _, body in
            switch body["method"] {
            case "eth_gasPrice": .result("0x77359400")
            case "eth_getBlockByNumber": .result(["number": "0x1", "baseFeePerGas": "0x3b9aca00"])
            case "eth_maxPriorityFeePerGas": .result("0x5f5e100")
            default: nil
            }
        }
        var fees = try await chain.fees(chainID: 100)
        XCTAssertEqual(fees.baseFee, 1_000_000_000)
        XCTAssertEqual(fees.gasPrice, 2_000_000_000)
        // Without the block, what the engine made of the price.
        servers.answers = { _, body in
            switch body["method"] {
            case "eth_gasPrice": .result("0x77359400")
            case "eth_maxPriorityFeePerGas": .result("0x5f5e100")
            default: nil
            }
        }
        fees = try await chain.fees(chainID: 100)
        XCTAssertEqual(fees.baseFee, 1_900_000_000)
        servers.answers = nil
        do {
            fees = try await chain.fees(chainID: 100)
            XCTFail("\(fees)")
        } catch { XCTAssertTrue(error is ChainFailure) }
    }

    /// The price of one server and the block of another are no pair when the
    /// settings changed in between.
    func testFeesOfOneSetting() async throws {
        use(["https://a.example"])
        let price = expectation(description: "the old price was asked for")
        servers.answers = { host, body in
            switch body["method"] {
            case "eth_gasPrice": .result(host == "a.example" ? "0x174876e800" : "0x77359400")
            case "eth_getBlockByNumber": .result(["number": "0x1", "baseFeePerGas": host == "a.example" ? "0x174876e800" : "0x3b9aca00"])
            case "eth_maxPriorityFeePerGas": .result("0x5f5e100")
            default: nil
            }
        }
        servers.whenAskedFor = { host, body in
            guard host == "a.example", body["method"] == "eth_gasPrice" else { return }
            try? await Task.sleep(for: .milliseconds(200))
            price.fulfill()
            try? await Task.sleep(for: .seconds(20))
        }
        async let fees = chain.fees(chainID: 100)
        await fulfillment(of: [price], timeout: 10)
        use(["https://b.example"])
        let pair = try await fees
        XCTAssertEqual(pair, ChainFees(gasPrice: 2_000_000_000, baseFee: 1_000_000_000))
    }

    /// The same where the block never comes.
    func testAPriceThatIsOutOfDateBeforeTheBlockFails() async throws {
        use(["https://a.example"])
        let block = expectation(description: "the block was asked for after the price came")
        block.assertForOverFulfill = false
        let isStuck = Mutex(true)
        servers.answers = { host, body in
            switch body["method"] {
            case "eth_gasPrice": .result(host == "a.example" ? "0x174876e800" : "0x77359400")
            case "eth_maxPriorityFeePerGas": .result("0x5f5e100")
            default: nil
            }
        }
        servers.whenAskedFor = { host, body in
            guard host == "a.example", body["method"] == "eth_getBlockByNumber" else { return }
            try? await Task.sleep(for: .milliseconds(300))
            block.fulfill()
            for _ in 0..<300 where isStuck.withLock(\.self) { try? await Task.sleep(for: .milliseconds(10)) }
        }
        async let fees = chain.fees(chainID: 100)
        await fulfillment(of: [block], timeout: 10)
        use(["https://b.example"])
        isStuck.withLock { $0 = false }
        let price = try await fees.gasPrice
        XCTAssertEqual(price, 2_000_000_000)
    }

    // MARK: - A contract's page

    private let app = OnchainAppRef(address: "0x00000095643CFfA7D9fae407a84dfCB6406456c6", chainID: 100)!

    private static func abiString(_ text: String) -> JSONValue {
        let encoder = ABIFunctionEncoder("_")
        try! encoder.encode(text)
        return .string(Data(try! encoder.encoded().dropFirst(4)).web3.hexString)
    }

    func testWhoVouchesForAPage() async throws {
        let shipped = ChainStore.gnosisURLs
        let hosts = shipped.map { URL(string: $0)!.host()! }
        let html = "<!doctype html><p>hi ü 🦇</p>"
        for host in hosts + ["my.node"] { servers[host] = .result(Self.abiString(html)) }

        use([shipped[0]])
        var page = try await chain.document(of: app)
        XCTAssertEqual(page.html, html)
        XCTAssertEqual(page.hash, Data(html.utf8).web3.keccak256.web3.hexString)
        XCTAssertEqual(page.standing, .untrusted, "one public server's word")
        XCTAssertEqual(page.trust.level, .unverified)
        XCTAssertEqual(page.trust.agreed, [hosts[0]])

        use(["https://my.node"])
        page = try await chain.document(of: app)
        XCTAssertEqual(page.standing, .trusted, "the user's own server")
        XCTAssertEqual(page.trust.level, .userConfigured)

        use(shipped, [.quorum, .direct])
        page = try await chain.document(of: app)
        XCTAssertEqual(page.standing, .trusted)
        XCTAssertEqual(page.trust.method, .quorum)
        XCTAssertEqual(page.trust.level, .verified)

        for (n, host) in hosts.enumerated() { servers[host] = .result(Self.abiString("<p>v\(n)</p>")) }
        page = try await chain.document(of: app)
        XCTAssertEqual(page.standing, .conflict)
        XCTAssertEqual(page.trust.dissented.count, 2)
        XCTAssertEqual(page.html, "<p>v0</p>", "what the user is asked about")
    }

    func testWhatIsNoPage() async throws {
        use(["https://a.example"])
        func why() async -> ChainFailure? {
            do {
                _ = try await chain.document(of: app)
                XCTFail("a page")
                return nil
            } catch { return error as? ChainFailure }
        }
        for answer: JSONValue in ["0x", "0x1234", .string("0x" + String(repeating: "ff", count: 64)), .null] {
            servers["a.example"] = .result(answer)
            let failure = await why()
            XCTAssertEqual(failure?.isNoPage, true, "\(answer): \(String(describing: failure))")
        }
        servers["a.example"] = .error(3, "execution reverted", data: "0x")
        var failure = await why()
        XCTAssertEqual(failure?.code, 3)
        servers["a.example"] = .result(.string("0x" + String(repeating: "00", count: (8 << 20) + 128)))
        failure = await why()
        XCTAssertEqual(failure?.isTooLarge, true, "\(String(describing: failure))")
        servers["a.example"] = nil
        failure = await why()
        XCTAssertEqual(failure?.isNoPage, false)
        XCTAssertNil(failure?.code)
    }

    // MARK: - Swarm's log scans

    private func scan(_ filter: [String: Any] = ["fromBlock": "0x1", "toBlock": "0x100"]) async throws -> JSONValue? {
        let bridge = AntChainBridge(chains: chain)
        let request = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "eth_getLogs", "params": [filter],
        ] as [String: Any])
        let reply = await bridge.serve(String(decoding: request, as: UTF8.self))
        return reply.flatMap(JSONValue.init(text:))
    }

    /// One server's word never settles a range, and ant is told when a
    /// smaller one would do.
    func testALogScanNeedsServersThatAgree() async throws {
        use(["https://a.example", "https://b.example"], [.myotis, .colibri, .quorum, .direct])
        (servers["a.example"], servers["b.example"]) = (.result([]), .result([]))
        var reply = try await scan()
        XCTAssertEqual(reply?["result"], [])
        XCTAssertEqual(Set(servers.asked.map(\.host)), ["a.example", "b.example"])

        servers["b.example"] = .error(-32603, "internal error")
        reply = try await scan()
        XCTAssertNil(reply?["result"])
        XCTAssertNotNil(reply?["error"])

        // One that has failed isn't asked for a while.
        use(["https://c.example", "https://d.example"], [.myotis, .colibri, .quorum, .direct])
        servers["c.example"] = .result([])
        servers["d.example"] = .error(-32005, "query returned more than 10000 results")
        reply = try await scan()
        XCTAssertEqual(reply?["error"]?["code"], .number(-32005))
        XCTAssertEqual(reply?["error"]?["message"], "Chain request failed: query returned more than 10000 results")
        XCTAssertEqual(prover.asked, [])
    }

    func testABusyServerDoesNotMakeAntHalveItsWindow() async throws {
        use(["https://a.example", "https://b.example"], [.quorum, .direct])
        for host in ["a.example", "b.example"] { servers[host] = .error(-32005, "daily request quota: limit reached") }
        let reply = try await scan()
        let message = try XCTUnwrap(reply?["error"]?["message"]?.string)
        XCTAssertFalse(AntLogScanErrors.antShrinksOn(message), message)
    }

    /// A first scan of the wallet's own transfers is wider than any quorum
    /// serves.
    func testTheWalletsScanMayComeFromOneServer() async throws {
        use(["https://a.example", "https://b.example"], [.quorum, .direct])
        servers["a.example"] = .error(-32005, "query exceeds max block range 50000")
        servers["b.example"] = .result([])
        let wallet = "0x" + String(repeating: "0", count: 24) + String(repeating: "11", count: 20)
        var filter: [String: Any] = [
            "address": AntChainBridge.xbzzToken, "topics": [AntChainBridge.transferTopic, wallet],
            "fromBlock": "0x1", "toBlock": "0x100000",
        ]
        var reply = try await scan(filter)
        XCTAssertEqual(reply?["result"], [], "\(String(describing: reply))")
        filter["address"] = "0x" + String(repeating: "22", count: 20)
        reply = try await scan(filter)
        XCTAssertNil(reply?["result"], "\(String(describing: reply))")
    }
}

/// The chain's servers.
nonisolated private final class Servers: Sendable {
    enum Reply {
        case result(JSONValue)
        case error(Int, String, data: JSONValue? = nil)
    }

    struct Ask: Sendable {
        let host: String
        let body: JSONValue
    }

    private struct State {
        var replies: [String: Reply] = [:]
        var asked: [Ask] = []
        var answers: (@Sendable (_ host: String, _ body: JSONValue) -> Reply?)?
        var whenAsked: (@Sendable (_ host: String, _ body: JSONValue) async -> Void)?
    }

    private let state = Mutex(State())

    subscript(host: String) -> Reply? {
        get { state.withLock { $0.replies[host] } }
        set { state.withLock { $0.replies[host] = newValue } }
    }

    var asked: [Ask] { state.withLock(\.asked) }
    var answers: (@Sendable (String, JSONValue) -> Reply?)? {
        get { nil }
        set { state.withLock { $0.answers = newValue } }
    }
    var whenAsked: (@Sendable (String) async -> Void)? {
        get { nil }
        set { whenAskedFor = newValue.map { then in { host, _ in await then(host) } } }
    }
    var whenAskedFor: (@Sendable (String, JSONValue) async -> Void)? {
        get { nil }
        set { state.withLock { $0.whenAsked = newValue } }
    }

    func answer(_ request: URLRequest, _ body: Data) async -> StubHTTP.Answer? {
        guard let host = request.url?.host(), let body = JSONValue(text: String(decoding: body, as: UTF8.self)) else { return nil }
        let (reply, whenAsked) = state.withLock {
            $0.asked.append(Ask(host: host, body: body))
            return ($0.answers?(host, body) ?? $0.replies[host], $0.whenAsked)
        }
        await whenAsked?(host, body)
        guard let reply else { return nil }
        var answer: [String: JSONValue] = ["jsonrpc": "2.0", "id": body["id"] ?? .null]
        switch reply {
        case .result(let result): answer["result"] = result
        case .error(let code, let message, let data):
            var error: [String: JSONValue] = ["code": .number(Double(code)), "message": .string(message)]
            error["data"] = data
            answer["error"] = .object(error)
        }
        return (try? JSONEncoder().encode(JSONValue.object(answer))).map { .init(200, String(decoding: $0, as: UTF8.self)) }
    }
}
