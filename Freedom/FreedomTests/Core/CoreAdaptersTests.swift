@testable import CoreKit
@testable import Freedom
import MyotisKit
import SwiftData
import Synchronization
import XCTest

/// What the app does for the engine: its servers, their answers, the light
/// client's proofs and the engine's own life. `NamingReplayTests` has the
/// lookups.
@MainActor
final class CoreAdaptersTests: XCTestCase {
    // MARK: - Servers

    func testTwoAddressesOfOneProviderCountOnce() {
        func same(_ a: String, _ b: String) -> Bool {
            CoreEndpoints.providers(of: [URL(string: a)!, URL(string: b)!]) == [0, 0]
        }
        XCTAssertTrue(same("https://rpc.example/a", "https://RPC.example.:8545/b?key=1"))
        XCTAssertTrue(same("https://eth-mainnet.g.alchemy.com/v2/1", "https://eth.alchemy.com/2"))
        XCTAssertTrue(same("https://lb.drpc.org/1", "https://eth.drpc.live"))
        XCTAssertTrue(same("http://localhost:8545", "http://127.0.0.1:8546"))
        XCTAssertTrue(same("http://[::1]:8545", "http://0.0.0.0"))
        XCTAssertFalse(same("https://a.example", "https://b.example"))
        XCTAssertFalse(same("https://notalchemy.com", "https://eth.alchemy.com"))
        XCTAssertFalse(same("http://192.168.1.2:8545", "http://192.168.1.3:8545"))
        let urls = ["https://a.example", "https://b.example", "https://a.example/2"].map { URL(string: $0)! }
        XCTAssertEqual(CoreEndpoints.providers(of: urls), [0, 1, 0])
    }

    func testAReferenceNamesNoServer() {
        let endpoints = CoreEndpoints()
        let url = URL(string: "https://rpc.example:8545/secret-key")!
        let reference = endpoints.reference(to: url)
        XCTAssertEqual(reference, endpoints.reference(to: url))
        XCTAssertNotEqual(reference, endpoints.reference(to: URL(string: "https://rpc.example:8545/")!))
        XCTAssertNotEqual(reference, CoreEndpoints().reference(to: url), "another run of the engine")
        XCTAssertNil(endpoints.url(reference, for: .names))
        XCTAssertEqual(endpoints.host(reference), "a server")

        endpoints.allow([url], for: .names)
        XCTAssertEqual(endpoints.url(reference, for: .names), url)
        XCTAssertNil(endpoints.url(reference, for: .tezos))
        XCTAssertEqual(endpoints.host(reference), "rpc.example:8545")

        endpoints.allow([], for: .names)
        XCTAssertNil(endpoints.url(reference, for: .names), "taken out of the settings")
    }

    // MARK: - Asking a server

    private let server = URL(string: "https://rpc.example/key")!

    func testAQuestionAndItsAnswer() async throws {
        let http = StubHTTP.client { request, body in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return .init(500, "\(String(decoding: body, as: UTF8.self)) from \(request.url!)")
        }
        let reply = try await http.rpc(server, #"{"id":1}"#)
        // What an error means is the engine's to say.
        XCTAssertEqual(reply.status, 500)
        XCTAssertEqual(String(decoding: reply.body, as: UTF8.self), #"{"id":1} from https://rpc.example/key"#)
        let json = try JSONEncoder().encode(CoreHTTP.Reply(status: 200, body: Data("ab".utf8)))
        XCTAssertEqual(JSONValue(text: String(decoding: json, as: UTF8.self)), .object(["status": .number(200), "body": .string("YWI=")]))
    }

    func testARedirectStaysWithTheServer() async throws {
        func reply(to location: String) async throws -> CoreHTTP.Reply {
            try await StubHTTP.client { [server] request, body in
                request.url == server
                    ? .init(307, headers: ["Location": location]) : .init(200, String(decoding: body, as: UTF8.self))
            }.rpc(server, "again")
        }
        let followed = try await reply(to: "https://rpc.example/v2")
        XCTAssertEqual(followed.status, 200)
        XCTAssertEqual(followed.body, Data("again".utf8), "asked as before")
        await assertRefuses(.refused) { _ = try await reply(to: "https://other.example/") }
        await assertRefuses(.refused) { _ = try await reply(to: "https://127.0.0.1/") }
        // Never to a connection anyone can read. The answer stands.
        for location in ["http://rpc.example/", "http://127.0.0.1/", "/v2", ""] {
            let kept = try await reply(to: location)
            XCTAssertEqual(kept.status, 307, location)
        }
    }

    func testABusyServerIsAskedAgain() async throws {
        let asked = Mutex(0)
        let http = StubHTTP.client { _, _ in
            let count = asked.withLock { $0 += 1; return $0 }
            return count < 3 ? .init(429, headers: ["Retry-After": "1"]) : .init(200, "now")
        }
        let reply = try await http.rpc(server, "")
        XCTAssertEqual(reply.body, Data("now".utf8))

        // Not for ever.
        asked.withLock { $0 = -100 }
        let given = try await http.rpc(server, "")
        XCTAssertEqual(given.status, 599)
        XCTAssertEqual(asked.withLock(\.self), -88)
    }

    func testAnAnswerThatIsTooLarge() async throws {
        let http = StubHTTP.client { request, _ in
            var answer = StubHTTP.Answer(headers: request.url!.path() == "/says" ? ["Content-Length": "11"] : [:])
            answer.chunks = [Data(count: 5), Data(count: request.url!.path() == "/fits" ? 5 : 6)]
            return answer
        }
        let fits = try await http.rpc(server.deletingLastPathComponent().appending(path: "fits"), "", upTo: 10)
        XCTAssertEqual(fits.body.count, 10)
        await assertRefuses(.tooLarge) { _ = try await http.rpc(self.server, "", upTo: 10) }
        await assertRefuses(.tooLarge) {
            _ = try await http.rpc(self.server.deletingLastPathComponent().appending(path: "says"), "", upTo: 10)
        }
    }

    func testAnswersInMemoryAreCounted() async throws {
        let http = StubHTTP.client { _, _ in
            var answer = StubHTTP.Answer()
            answer.chunks = [Data(count: 30 << 20)]
            return answer
        }
        let limit = 40 << 20
        var first: CoreHTTP.Reply? = try await http.rpc(server, "", upTo: limit)
        var second: CoreHTTP.Reply? = try await http.rpc(server, "", upTo: limit)
        XCTAssertEqual([first, second].compactMap(\.?.body.count), [30 << 20, 30 << 20])
        await assertRefuses(.busy) { _ = try await http.rpc(self.server, "", upTo: limit) }
        (first, second) = (nil, nil)
        let later = try await http.rpc(server, "", upTo: limit)
        XCTAssertEqual(later.body.count, 30 << 20)
    }

    func testAnEndedRequestEndsAtTheServer() async throws {
        let ended = expectation(description: "the connection was closed")
        let started = expectation(description: "asked")
        let http = StubHTTP.client { _, _ in
            started.fulfill()
            try? await Task.sleep(for: .seconds(30))
            if Task.isCancelled { ended.fulfill() }
            return nil
        }
        let request = Task { try await http.rpc(server, "") }
        await fulfillment(of: [started], timeout: 5)
        request.cancel()
        await fulfillment(of: [ended], timeout: 5)
        do {
            _ = try await request.value
            XCTFail("answered")
        } catch is CancellationError {}
        await assertRefuses(.network) { _ = try await StubHTTP.client { _, _ in nil }.rpc(self.server, "") }
    }

    /// One can be over before anyone waits for it. It ends all the same.
    func testARequestEndedAtAnyMomentEnds() async throws {
        let http = StubHTTP.client { _, _ in .init(200, "now") }
        let count = 300
        let ended = expectation(description: "every request ended")
        ended.expectedFulfillmentCount = count
        for number in 0..<count {
            let request = Task.detached { [server] in
                defer { ended.fulfill() }
                do {
                    let reply = try await http.rpc(server, "")
                    XCTAssertEqual(reply.body, Data("now".utf8))
                } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            }
            Task.detached {
                try? await Task.sleep(for: .microseconds(number * 5))
                request.cancel()
            }
        }
        await fulfillment(of: [ended], timeout: 20)
    }

    func testATezosNode() async throws {
        let http = StubHTTP.client { request, body in
            switch request.url!.path() {
            case "/mainnet/sent-on": .init(302, headers: ["Location": "https://tezos.example/mainnet/"])
            case "/mainnet/missing": .init(404, "a long page")
            default: .init(200, "\(request.httpMethod!) \(String(decoding: body, as: UTF8.self))")
            }
        }
        let node = URL(string: "https://tezos.example/mainnet")!
        let got = try await http.tezos(node, path: "/chains/main/chain_id", post: nil)
        XCTAssertEqual(got.body, Data("GET ".utf8))
        let sent = try await http.tezos(node, path: "/chains", post: "{}")
        XCTAssertEqual(sent.body, Data("POST {}".utf8))
        let missing = try await http.tezos(node, path: "/missing", post: nil)
        XCTAssertEqual(missing.status, 404)
        XCTAssertTrue(missing.body.isEmpty)
        await assertRefuses(.refused) { _ = try await http.tezos(node, path: "/sent-on", post: nil) }
        // A path can't lead to another server.
        let bare = URL(string: "https://tezos.example")!
        await assertRefuses(.refused) { _ = try await http.tezos(bare, path: ".evil.example/", post: nil) }
        await assertRefuses(.refused) { _ = try await http.tezos(bare, path: "@evil.example/", post: nil) }
    }

    // MARK: - What a contract has the app ask

    func testAGatewayMustBeAPublicHTTPSServer() async {
        for url in [
            "http://example.com/", "https://127.0.0.1/", "https://localhost/", "https://192.168.1.1/", "https://[::1]/",
            "https://user:pass@example.com/", "ftp://example.com/", "", "https://a.example/\0",
        ] {
            await assertRefuses(.refused, url) { _ = try await CoreGateway.fetch(url, post: nil, upTo: 10) }
        }
    }

    func testAGatewayRequestThatWasEndedBefore() async throws {
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await CoreGateway.fetch("https://gateway.invalid/", post: Data(), upTo: 10)
        }
        do {
            _ = try await request.value
            XCTFail("answered")
        } catch is CancellationError {}
    }

    // MARK: - The shell

    private func shell(_ light: any LightClient, _ stack: ChainStackBundle, gateway: @escaping CoreShell.Gateway) -> CoreShell {
        CoreShell(settings: stack.settings, myotis: light, http: StubHTTP.client { _, _ in .init() }, gateway: gateway)
    }

    private func ask(
        _ shell: CoreShell, _ method: String, _ params: String, _ endpoints: CoreEndpoints = .init()
    ) async throws -> String {
        let handler = try XCTUnwrap(shell.handlers(endpoints)[method])
        let result = try await handler(CoreRequest(method: method, params: Data(params.utf8)))
        return String(decoding: try JSONEncoder().encode(AnyEncodable(result)), as: UTF8.self)
    }

    func testOnlyConfiguredServersAreAsked() async throws {
        let stack = try ChainStackBundle()
        let shell = shell(ScriptedLightClient(), stack) { _, _, _ in throw CoreRefusal.network }
        let endpoints = CoreEndpoints()
        let reference = endpoints.reference(to: server)
        await assertRefuses(.staleGeneration) {
            _ = try await self.ask(shell, "shell.rpc", #"{"endpoint":"\#(reference)","body":"","generations":{"ens":1}}"#, endpoints)
        }
        endpoints.allow([server], for: .names)
        let answer = try await ask(
            shell, "shell.rpc", #"{"endpoint":"\#(reference)","body":"","generations":{"ens":1}}"#, endpoints
        )
        XCTAssertTrue(answer.contains(#""status":200"#), answer)
        await assertRefuses(.staleGeneration) {
            _ = try await self.ask(
                shell, "shell.tezos", #"{"endpoint":"\#(reference)","method":"GET","path":"/","generations":{"tezos":1}}"#, endpoints
            )
        }
    }

    /// What the engine wanted before a change isn't done after it, even if
    /// it would be possible.
    func testWorkFromBeforeAChangeIsNotStarted() async throws {
        let stack = try ChainStackBundle()
        let light = ScriptedLightClient()
        let shell = shell(light, stack) { _, _, _ in (200, Data()) }
        let endpoints = CoreEndpoints()
        endpoints.allow([server], for: .names)
        endpoints.allow([server], for: .tezos)
        endpoints.adopt(.init(ens: 2, tezos: 5, lifecycle: 3))
        endpoints.adopt(.init(ens: 1, lifecycle: 4))
        XCTAssertEqual(endpoints.generations, .init(ens: 2, tezos: 5, lifecycle: 4), "none goes back")

        let endpoint = #""endpoint":"\#(endpoints.reference(to: server))""#
        func ask(_ method: String, _ params: String, _ generations: String) async throws -> String {
            try await self.ask(shell, method, "{\(params),\"generations\":\(generations)}", endpoints)
        }
        for (method, params, old, new) in [
            ("shell.rpc", #"\#(endpoint),"body":"""#, #"{"ens":1}"#, #"{"ens":2}"#),
            ("shell.gateway", #""url":"https://gw.example/","method":"GET""#, #"{"ens":1}"#, #"{"ens":3}"#),
            ("shell.tezos", #"\#(endpoint),"method":"GET","path":"/""#, #"{"tezos":4}"#, #"{"tezos":5}"#),
        ] {
            for old in [old, #"{"lifecycle":9}"#, "null"] {
                await assertRefuses(.staleGeneration, "\(method) \(old)") { _ = try await ask(method, params, old) }
            }
            _ = try await ask(method, params, new)
        }
        let call = #""myotis":"call","to":"0x01","data":"0x02""#
        for old in [#"{"lifecycle":3}"#, #"{"ens":9}"#] {
            await assertRefuses(.staleGeneration, old) { _ = try await ask("shell.verified", call, old) }
        }
        XCTAssertEqual(light.asked, [])
        let new = try await ask("shell.verified", call, #"{"lifecycle":4}"#)
        XCTAssertTrue(new.contains("result_hex"), new)
    }

    func testNoGatewayIsAskedAgainstTheUsersWill() async throws {
        let stack = try ChainStackBundle()
        let asked = Mutex<[String]>([])
        let shell = shell(ScriptedLightClient(), stack) { url, body, limit in
            asked.withLock { $0.append("\(url) \(body.map { String(decoding: $0, as: UTF8.self) } ?? "-") \(limit)") }
            return (200, Data("{}".utf8))
        }
        stack.settings.enableCcipRead = false
        await assertRefuses(.refused) {
            _ = try await self.ask(
                shell, "shell.gateway", #"{"url":"https://gw.example/","method":"GET","generations":{"ens":1}}"#
            )
        }
        XCTAssertEqual(asked.withLock(\.self), [])

        stack.settings.enableCcipRead = true
        for ask in [
            #""url":"https://gw.example/1","method":"GET""#, #""url":"https://gw.example/2","method":"POST","body":"{}""#,
        ] {
            _ = try await self.ask(shell, "shell.gateway", #"{\#(ask),"generations":{"ens":1}}"#)
        }
        XCTAssertEqual(asked.withLock(\.self), ["https://gw.example/1 - 737280", "https://gw.example/2 {} 737280"])
    }

    private static let proof = #"{"myotis":"call","to":"0x01","data":"0x02","generations":{"lifecycle":1}}"#

    func testWhatTheLightClientProves() async throws {
        let stack = try ChainStackBundle()
        let light = ScriptedLightClient()
        let shell = shell(light, stack) { _, _, _ in throw CoreRefusal.network }
        func prove(_ outcome: MyotisCallOutcome) async throws -> JSONValue? {
            light.outcome = outcome
            return JSONValue(text: try await ask(shell, "shell.verified", Self.proof))
        }
        func failure(_ why: String) -> JSONValue { .object(["failure": .string(why)]) }

        var seen = try await prove(.ok(resultHex: "0xAb", block: 7))
        XCTAssertEqual(seen, .object(["result_hex": .string("0xAb"), "optimistic_block_number": .number(7)]))
        XCTAssertEqual(light.asked, ["1 0x01 0x02"])
        seen = try await prove(.ok(resultHex: "0x"))
        XCTAssertEqual(seen, .object(["result_hex": .string("0x"), "optimistic_block_number": .null]))
        seen = try await prove(.revert(dataHex: "0x"))
        XCTAssertEqual(seen, .object(["revert": .string("0x")]))
        // Bytes that aren't are no answer: a name would seem to have none.
        for hex in ["", "0", "0x1", "0xzz", "12"] {
            seen = try await prove(.revert(dataHex: hex))
            XCTAssertEqual(seen, failure("invalid_argument"), hex)
        }
        seen = try await prove(.ok(resultHex: "0x" + String(repeating: "00", count: 1 << 19)))
        XCTAssertEqual(seen, failure("too_large"), "more than the engine takes at once")
        seen = try await prove(.unavailable(reason: "syncing"))
        XCTAssertEqual(seen, failure("unavailable"))
        seen = try await prove(.error("x"))
        XCTAssertEqual(seen, failure("error"))

        light.whileProving = { light.isReady = false }
        seen = try await prove(.ok(resultHex: "0x"))
        XCTAssertEqual(seen, failure("lifecycle"), "it went away meanwhile")
        light.asked = []
        seen = try await prove(.ok(resultHex: "0x"))
        XCTAssertEqual(seen, failure("unavailable"))
        XCTAssertEqual(light.asked, [])
        let unknown = try await ask(shell, "shell.verified", Self.proof.replacing("myotis", with: "colibri"))
        XCTAssertEqual(JSONValue(text: unknown), failure("invalid_argument"))
    }

    /// A proof can't be stopped, so the engine stopping to wait makes no room.
    func testAtMostEightProofsAtOnce() async throws {
        let stack = try ChainStackBundle()
        let light = ScriptedLightClient()
        var held: [CheckedContinuation<Void, Never>] = []
        light.whileProving = { await withCheckedContinuation { held.append($0) } }
        let shell = shell(light, stack) { _, _, _ in throw CoreRefusal.network }
        let running = (0..<8).map { _ in Task { try await ask(shell, "shell.verified", Self.proof) } }
        while held.count < 8 { await Task.yield() }
        running.forEach { $0.cancel() }
        let ninth = try await ask(shell, "shell.verified", Self.proof)
        XCTAssertEqual(ninth, #"{"failure":"unavailable"}"#)
        held.forEach { $0.resume() }
        for task in running { _ = try await task.value }
        light.whileProving = nil
        let later = try await ask(shell, "shell.verified", Self.proof)
        XCTAssertTrue(later.contains("result_hex"), later)
    }

    // MARK: - The engine's life

    /// Three starts in a minute, then no more: an engine that fails at once
    /// would do nothing else.
    func testAnEngineThatKeepsFailingIsLeftAlone() async throws {
        var starts = 0
        let runtime = CoreRuntime { _ in
            starts += 1
            throw CoreEnd.storage
        }
        var ends: [CoreEnd?] = []
        for _ in 0..<5 {
            do {
                _ = try await runtime.run()
                XCTFail("it runs")
            } catch { ends.append(error as? CoreEnd) }
        }
        XCTAssertEqual(ends, [.storage, .storage, .storage, .failed, .failed])
        XCTAssertEqual(starts, 3)
    }

    func testAnEngineThatHangsIsNotStartedAgain() async throws {
        var starts = 0
        let runtime = CoreRuntime { _ in
            starts += 1
            throw CoreEnd.hung
        }
        for _ in 0..<3 {
            do {
                _ = try await runtime.run()
                XCTFail("it runs")
            } catch let end as CoreEnd {
                XCTAssertEqual(end, .hung)
            }
        }
        XCTAssertEqual(starts, 1)
    }

    func testAfterItsEndTheEngineStartsAnew() async throws {
        let stack = try ChainStackBundle()
        let root = URL.temporaryDirectory.appending(path: "runtime-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = CoreRuntime(shell: shell(ScriptedLightClient(), stack) { _, _, _ in throw CoreRefusal.network }, root: root)
        async let one = runtime.run()
        async let two = runtime.run()
        let (first, second) = try await (one, two)
        XCTAssertTrue(first === second, "whoever comes while it starts gets the same")
        await first.session.close()
        async let three = runtime.run()
        async let four = runtime.run()
        let (third, fourth) = try await (three, four)
        XCTAssertFalse(third === first)
        XCTAssertTrue(third === fourth, "one that ended is followed by one")
        await third.session.close()
    }

    // MARK: - Helpers

    private func assertRefuses(
        _ refusal: CoreRefusal, _ note: String = "", line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("answered \(note)", line: line)
        } catch {
            XCTAssertEqual(error as? CoreRefusal, refusal, "\(error) \(note)", line: line)
        }
    }
}

private struct AnyEncodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
