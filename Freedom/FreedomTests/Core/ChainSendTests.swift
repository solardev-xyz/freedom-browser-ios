@testable import CoreKit
@testable import Freedom
import MyotisKit
import Synchronization
import web3
import XCTest

/// How a signed transaction gets out: by the ways the user's settings allow,
/// and what the app is told of it. Which answers count as what is the
/// engine's to know (freedom-core design 0005, Broadcast).
@MainActor
final class ChainSendTests: XCTestCase {
    private var stack: ChainStackBundle!
    private var chain: CoreChain!
    private var runtime: CoreRuntime!
    private var profile: URL!
    /// By host.
    private let servers = Mutex<[String: StubHTTP.Answer]>([:])
    private let asked = Mutex<[String]>([])
    private let whenAsked = Mutex<(@Sendable () async -> Void)?>(nil)

    private let raw = "0x02f8aa"
    private var txHash: String { raw.web3.hexData!.web3.keccak256.web3.hexString }

    override func setUp() async throws {
        stack = try ChainStackBundle()
        stack.light.isReady = false
        profile = .temporaryDirectory.appending(path: "send-\(UUID().uuidString)")
        let http = StubHTTP.client { [weak self] request, body in await self?.answer(request, body) }
        runtime = CoreRuntime(
            shell: CoreShell(settings: stack.settings, myotis: stack.light, prover: ScriptedProver(), http: http), root: profile
        )
        chain = CoreChain(
            runtime: runtime, setups: Derived { [stack] in ChainSetup.all(in: stack!.chainStore, stack!.settings) },
            myotis: stack.light
        )
        use(["https://a.example", "https://b.example"])
    }

    override func tearDown() async throws {
        await (try? runtime.run())?.session.close()
        try? FileManager.default.removeItem(at: profile)
    }

    private func use(_ urls: [String], _ order: [ChainSource] = [.myotis, .direct]) {
        stack.chainStore.updateRPCURLs(forChainID: 100, urls)
        var policy = stack.chainStore.policy(forChainID: 100)
        (policy.readOrder, policy.broadcastOrder) = ([.direct], order)
        stack.chainStore.updatePolicy(forChainID: 100, policy)
    }

    /// Only what is sent is noted.
    private nonisolated func answer(_ request: URLRequest, _ body: Data) async -> StubHTTP.Answer? {
        let host = request.url!.host()!
        let ask = JSONValue(text: String(decoding: body, as: UTF8.self))
        guard ask?["method"] == "eth_sendRawTransaction" else { return servers.withLock { $0["lookup"] } }
        asked.withLock { $0.append(host) }
        await whenAsked.withLock(\.self)?()
        return servers.withLock { $0[host] }
    }

    private var hosts: [String] { asked.withLock(\.self) }

    private func answer(_ host: String, _ body: String, status: Int = 200) {
        servers.withLock { $0[host] = .init(status, body) }
    }

    private func take(_ host: String) { answer(host, #"{"jsonrpc":"2.0","id":1,"result":"\#(txHash)"}"#) }

    private func refuse(_ host: String, _ code: Int, _ message: String) {
        answer(host, #"{"jsonrpc":"2.0","id":1,"error":{"code":\#(code),"message":"\#(message)"}}"#)
    }

    private func send() async throws -> SentTransaction { try await chain.send(raw, chainID: 100) }

    private func assertSent(certain: Bool = true, line: UInt = #line) async {
        do {
            let sent = try await send()
            XCTAssertEqual(sent, SentTransaction(hash: txHash, isCertain: certain), line: line)
        } catch { XCTFail("\(error)", line: line) }
    }

    private func assertNotSent(_ code: Int?, _ message: String? = nil, line: UInt = #line) async {
        do {
            let sent = try await send()
            XCTFail("\(sent)", line: line)
        } catch {
            let failure = error as? ChainFailure
            XCTAssertNotNil(failure, line: line)
            XCTAssertEqual(failure?.code, code, line: line)
            if let message { XCTAssertEqual(failure?.message, message, line: line) }
        }
    }

    // MARK: - The light client

    func testTheLightClientSendsFirst() async {
        stack.light.isReady = true
        stack.light.broadcast = .sent(hash: txHash)
        await assertSent()
        XCTAssertEqual(stack.light.sent, [raw])
        XCTAssertEqual(hosts, [])
    }

    /// Its peers may have it, or nobody should: either way no server gets it.
    func testWhereTheLightClientIsTheEnd() async {
        take("a.example")
        stack.light.isReady = true
        stack.light.broadcast = .uncertain(reason: "no peers accepted the transaction")
        await assertSent(certain: false)
        stack.light.broadcast = .sent(hash: "0x" + String(repeating: "ab", count: 32))
        await assertSent(certain: false)
        stack.light.broadcast = .refused(code: -32000, reason: "nonce too low")
        await assertNotSent(-32000, "nonce too low")
        stack.light.broadcast = .refused(code: -32602, reason: "not a transaction")
        await assertNotSent(-32602, "not a transaction")
        XCTAssertEqual(hosts, [])
    }

    func testAServerSendsWhereTheLightClientDoesNot() async {
        take("a.example")
        await assertSent()
        XCTAssertEqual(stack.light.sent, [], "not ready")

        stack.light.isReady = true
        stack.light.broadcast = .notRunning
        await assertSent()
        XCTAssertEqual(stack.light.sent, [raw])

        stack.settings.setMyotisNetworkEnabled(.gnosis, false)
        await assertSent()
        stack.settings.setMyotisNetworkEnabled(.gnosis, true)
        use(["https://a.example"], [.direct])
        await assertSent()
        XCTAssertEqual(stack.light.sent, [raw], "switched off, then not among the ways")
        XCTAssertEqual(hosts, Array(repeating: "a.example", count: 4))
    }

    func testWhatTheLightClientSays() {
        XCTAssertEqual(MyotisBroadcastOutcome.decode(#"{"txHash":"0xaa"}"#), .sent(hash: "0xaa"))
        XCTAssertEqual(
            MyotisBroadcastOutcome.decode(#"{"status":"rejected","reason":"nonce too low"}"#),
            .refused(code: -32000, reason: "nonce too low")
        )
        XCTAssertEqual(MyotisBroadcastOutcome.decode(#"{"error":"bad","code":-32602}"#), .refused(code: -32602, reason: "bad"))
        // Nothing here says that no peer has it.
        for text in [#"{"error":"bad","code":-32000}"#, #"{"error":"bad"}"#, "{}", "nonsense"] {
            guard case .uncertain = MyotisBroadcastOutcome.decode(text) else { XCTFail(text); continue }
        }
    }

    // MARK: - The servers

    func testAServerThatIsNotThereHasNotSeenIt() async {
        take("b.example")
        await assertSent()
        XCTAssertEqual(hosts, ["a.example", "b.example"])
        servers.withLock { $0 = [:] }
        await assertNotSent(nil)
        refuse("a.example", -32000, "nonce too low")
        await assertNotSent(-32000, "nonce too low")
    }

    /// Whatever isn't clearly a refusal may be out.
    func testAnswersThatSayNothing() async {
        use(["https://a.example"])
        for reply in [
            #"{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"internal error"}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"unknown transaction type"}}"#,
            #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"already known"}}"#,
            #"{"jsonrpc":"2.0","id":1,"result":"0x\#(String(repeating: "ab", count: 32))"}"#,
            #"{"jsonrpc":"2.0","id":1}"#, "<html>",
        ] {
            answer("a.example", reply)
            await assertSent(certain: false)
        }
        answer("a.example", "oops", status: 502)
        await assertSent(certain: false)
        // The network knows it: then it is out.
        answer("lookup", #"{"jsonrpc":"2.0","id":1,"result":{"hash":"\#(txHash)"}}"#)
        await assertSent()
    }

    /// The first server has seen what it sent on to nowhere.
    func testARedirectToNowhere() async {
        use(["https://a.example"])
        servers.withLock { $0["a.example"] = .init(307, headers: ["Location": "https://a.example/gone"]) }
        let count = Mutex(0)
        whenAsked.withLock { slot in
            slot = { [unowned self] in
                let isFirst = count.withLock { count in
                    count += 1
                    return count == 1
                }
                if !isFirst { servers.withLock { $0["a.example"] = nil } }
            }
        }
        await assertSent(certain: false)
    }

    /// The connection breaks off, or never came about: what the system calls
    /// it doesn't tell the two apart.
    func testAServerThatAnsweredHasSeenIt() async {
        use(["https://a.example"])
        for code: URLError.Code in [.notConnectedToInternet, .secureConnectionFailed, .cannotConnectToHost] {
            var answer = StubHTTP.Answer(200, #"{"jsonrpc":"#)
            answer.breaksOff = code
            servers.withLock { [answer] in $0["a.example"] = answer }
            await assertSent(certain: false)
            answer.status = nil
            servers.withLock { [answer] in $0["a.example"] = answer }
            await assertNotSent(nil)
        }
    }

    // MARK: - Once more

    /// The light client says "sent" once a single peer has it. The servers
    /// say more.
    func testOnceMoreGoesPastTheLightClient() async throws {
        stack.light.isReady = true
        stack.light.broadcast = .sent(hash: txHash)
        take("a.example")
        let sent = try await chain.sendAgain(raw, chainID: 100)
        XCTAssertEqual(sent, SentTransaction(hash: txHash, isCertain: true))
        XCTAssertEqual(stack.light.sent, [])
        XCTAssertEqual(hosts, ["a.example"])
    }

    func testWhereNoServerMaySendItGoesTheOldWay() async throws {
        use(["https://a.example"], [.myotis])
        stack.light.isReady = true
        stack.light.broadcast = .sent(hash: txHash)
        let sent = try await chain.sendAgain(raw, chainID: 100)
        XCTAssertEqual(sent, SentTransaction(hash: txHash, isCertain: true))
        XCTAssertEqual(stack.light.sent, [raw])
        XCTAssertEqual(hosts, [])
    }

    /// Only if all of them do, and none may have it.
    func testWhetherEveryServerTurnedItDown() async throws {
        func wasRefused() async -> Bool? {
            do {
                let sent = try await chain.sendAgain(raw, chainID: 100)
                XCTAssertFalse(sent.isCertain)
                return nil
            } catch { return (error as? ChainFailure)?.wasRefused }
        }
        refuse("a.example", -32000, "transaction underpriced")
        refuse("b.example", -32000, "insufficient funds for gas * price + value")
        var refused = await wasRefused()
        XCTAssertEqual(refused, true)
        answer("a.example", "oops", status: 502)
        refused = await wasRefused()
        XCTAssertNil(refused)
        servers.withLock { $0 = [:] }
        refused = await wasRefused()
        XCTAssertEqual(refused, false, "nobody was there")
    }

    // MARK: - Ends

    /// The user has approved it, so it goes on without whoever asked for it,
    /// and what became of it is known.
    func testNobodyWaitsForIt() async throws {
        take("a.example")
        let task = Task { try await send() }
        whenAsked.withLock { $0 = { task.cancel(); try? await Task.sleep(for: .milliseconds(100)) } }
        let sent = try await task.value
        XCTAssertEqual(sent, SentTransaction(hash: txHash, isCertain: true))

        let never = Task { try await send() }
        never.cancel()
        do {
            let sent = try await never.value
            XCTFail("\(sent)")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(hosts, ["a.example"])
    }

    /// Then nobody says whether the server has it.
    func testTheEngineEndsMeanwhile() async throws {
        let session = try await runtime.run().session
        whenAsked.withLock { $0 = { _ = await session.close() } }
        await assertSent(certain: false)
        XCTAssertEqual(hosts, ["a.example"])
    }

    func testOnlyATransactionIsSent() async {
        for raw in ["", "0x", "0xzz", "hello"] {
            do {
                _ = try await chain.send(raw, chainID: 100)
                XCTFail("sent \(raw)")
            } catch { XCTAssertEqual((error as? ChainFailure)?.code, -32602, raw) }
        }
        do {
            _ = try await chain.send(raw, chainID: 424_242)
            XCTFail("sent on no chain")
        } catch { XCTAssertNil((error as? ChainFailure)?.code) }
        XCTAssertEqual(hosts, [])
    }
}
