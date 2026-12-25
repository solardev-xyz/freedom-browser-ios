@testable import CoreKit
@testable import Freedom
import XCTest

/// What the engine asks the app for about Swarm, between a scripted engine
/// and a scripted node (freedom-core's design 0015, "Requests the core
/// makes").
final class SwarmShellTests: XCTestCase {
    private var node: ScriptedSwarm!
    private let engine = ScriptedEngine()
    private let parents = SwarmParents()
    private let phase = Shared(SwarmNodePhase.ready)
    private let whyNot = Shared<String?>(nil)
    private let closed = Shared<[String]>([])
    private var session: CoreSession!
    private var asking: Task<Void, Error>?

    override func setUp() async throws { node = try await ScriptedSwarm() }

    override func tearDown() async throws {
        asking?.cancel()
        engine.end(.closed)
        node.stop()
        (session, node) = (nil, nil)
    }

    /// A page's request that is under way, and its number.
    @discardableResult
    private func begin(
        _ parts: [SwarmParent.Part] = [], waits: Bool = true, subscriber: SwarmParent.Subscriber? = nil,
        manifest: (@Sendable (URL) async throws -> (status: Int, body: Data))? = nil
    ) async throws -> UInt64 {
        let door = await MainActor.run { [phase, whyNot] in
            SwarmDoor(
                phase: { phase.now }, whyNotPublishing: { whyNot.now }, patience: .milliseconds(400)
            )
        }
        let shell = SwarmShell(
            door: door, gateway: SwarmGateway(address: node.address), parents: parents,
            unsubscribe: { [closed] id in closed.now.append(id) }
        )
        let session = try await engine.session(shell.handlers)
        self.session = session
        let parent = SwarmParent(
            session: session, parts: parts, waitsForNode: waits, subscriber: subscriber, manifest: manifest
        )
        asking = Task { [parents] in
            let _: CoreSession.Nothing = try await parents.with(parent) {
                try await session.request("swarm.request", deadline: .progress, begun: $0)
            }
        }
        let request = try await engine.next()
        guard case .number(let id)? = JSONValue(text: request)?["id"] else { throw NeverCame() }
        return UInt64(id)
    }

    private func call(
        _ id: Int, for parent: UInt64, _ form: String, _ method: String, _ path: String, query: String = "[]",
        headers: String = "[]", body: String? = nil, most: Int = 65536, stream: Bool = false
    ) {
        engine.ask(id, "shell.swarm_api", """
        {"for":\(parent),"form":"\(form)","method":"\(method)","path":"\(path)","query":\(query),"headers":\(headers),\
        \(body.map { "\"body\":\($0)," } ?? "")"max_bytes":\(most),"stream":\(stream)}
        """)
    }

    private func answer(_ line: UInt = #line) async throws -> JSONValue {
        let text = try await engine.next(line: line)
        return try XCTUnwrap(JSONValue(text: text), text, line: line)
    }

    private func stream(of id: UInt64, line: UInt = #line) async throws -> (UInt8, Data) {
        let frame = try await engine.nextFrame(line: line)
        guard frame.kind != CoreFrame.message else { XCTFail(String(decoding: frame.payload, as: UTF8.self)); throw NeverCame() }
        let (stream, rest) = try CoreFrame.read(stream: frame.payload)
        XCTAssertEqual(stream, id)
        return (frame.kind, rest)
    }

    private func credit(_ id: UInt64, _ bytes: UInt32) {
        engine.send(CoreFrame.streamCredit, CoreFrame.stream(id, withUnsafeBytes(of: bytes.bigEndian) { Data($0) }))
    }

    // MARK: - Answers in one piece

    func testACallIsMadeAsTheEngineSays() async throws {
        let parent = try await begin()
        let heard = Shared<[String: String]>([:])
        node.answers { exchange in
            heard.now = exchange.headers
            let body = try await exchange.body()
            try await exchange.answer(
                201, ["Content-Type": "application/json", "Swarm-Tag": "7", "X-Else": "no", "ETag": "no"], "got \(body.count)"
            )
        }
        call(
            1, for: parent, "bzz_file", "POST", "/bzz", query: #"[["name","a b&c=ü.txt"]]"#,
            headers: #"[["content-type","text/plain"],["swarm-pin","true"]]"#, body: #"{"base64":"aGVsbG8="}"#
        )
        let result = try await answer()["result"]
        XCTAssertEqual(result?["status"], 201)
        XCTAssertEqual(result?["status_text"], "Created")
        XCTAssertEqual(
            result?["headers"], [["content-length", "5"], ["content-type", "application/json"], ["swarm-tag", "7"]]
        )
        XCTAssertEqual(result?["body_base64"], .string(Data("got 5".utf8).base64EncodedString()))
        XCTAssertEqual(node.seen, ["POST /bzz?name=a%20b%26c%3D%C3%BC.txt"])
        let headers = heard.now
        XCTAssertEqual(headers["content-type"], "text/plain")
        XCTAssertEqual(headers["swarm-pin"], "true")
        XCTAssertEqual(headers["accept"], "application/json, text/plain, */*")
        XCTAssertEqual(headers["accept-encoding"], "identity")
        XCTAssertNil(headers["cookie"])
    }

    func testWhatGoesWrongHasAName() async throws {
        let parent = try await begin()
        node.answers { exchange in
            switch exchange.path {
            case "/chunks/big": try await exchange.answer(200, [:], Data(count: 101))
            case "/chunks/bigger":
                try await exchange.begin(length: nil)
                try await exchange.write(Data(count: 101))
            case "/chunks/short":
                try await exchange.begin(length: 50)
                try await exchange.write(Data(count: 20))
                exchange.breakOff()
            case "/chunks/moved": try await exchange.answer(302, ["Location": "/chunks/elsewhere"], "moved")
            case "/pss/send/a/b":
                try await exchange.begin(201, length: 50)
                exchange.breakOff()
            default: try await exchange.answer(500, [:], Data(repeating: 65, count: 20000))
            }
        }
        for (id, path, failure) in [(1, "big", "too_large"), (2, "bigger", "too_large"), (3, "short", "error")] {
            call(id, for: parent, "chunk", "GET", "/chunks/\(path)", most: 100)
            let reply = try await answer()
            XCTAssertEqual(reply["result"], ["failed": .string(failure)], path)
        }
        // A node's own refusal is an answer, of which the engine reads the
        // beginning, and nobody is sent anywhere else.
        call(4, for: parent, "chunk", "GET", "/chunks/broken", most: 100)
        var reply = try await answer()
        XCTAssertEqual(reply["result"]?["status"], 500)
        XCTAssertEqual(reply["result"]?["body_base64"]?.string.flatMap { Data(base64Encoded: $0)?.count }, 8192)
        call(5, for: parent, "chunk", "GET", "/chunks/moved")
        reply = try await answer()
        XCTAssertEqual(reply["result"]?["status"], 302)
        // The node has the message, so it isn't said to have failed.
        call(6, for: parent, "pss_send", "POST", "/pss/send/a/b", body: #"{"base64":""}"#)
        reply = try await answer()
        XCTAssertEqual(reply["result"]?["status"], 201)
        XCTAssertEqual(reply["result"]?["body_base64"], "")

        node.stop()
        var id = 6
        try await waitUntil {
            id += 1
            self.call(id, for: parent, "chunk", "GET", "/chunks/gone")
            return try! await self.answer()["result"] == ["failed": "unreachable"]
        }
        phase.now = .off
        call(id + 1, for: parent, "chunk", "GET", "/chunks/gone")
        reply = try await answer()
        XCTAssertEqual(reply["result"], ["failed": "stopped"])
    }

    /// The engine is told which rule it broke, and keeps running.
    func testWhatNobodyShouldAskForIsRefused() async throws {
        let parent = try await begin()
        func rule(_ note: String, line: UInt = #line) async throws -> JSONValue? {
            let error = try await answer()["error"]
            XCTAssertEqual(error?["code"], "invalid_argument", note, line: line)
            return error?["data"]?["rule"]
        }
        call(1, for: parent + 7, "chunk", "GET", "/chunks/a")
        var found = try await rule("nobody asked")
        XCTAssertEqual(found, "ended")
        for (id, form, method, path) in [
            (2, "chunk", "GET", "/wallet"), (3, "chunk", "POST", "/chunks/a"), (4, "stamps", "GET", "/stamps/a"),
            (5, "chunk", "GET", "/chunks/"), (6, "withdraw", "POST", "/wallet/withdraw/xdai"),
        ] {
            call(id, for: parent, form, method, path)
            found = try await rule(path)
            XCTAssertEqual(found, "form", path)
        }
        engine.ask(7, "shell.swarm_part", #"{"for":\#(parent),"part":0}"#)
        found = try await rule("there is none")
        XCTAssertEqual(found, "value")
        XCTAssertEqual(node.seen, [])
    }

    // MARK: - Bodies

    func testADownloadIsPassedOn() async throws {
        let parent = try await begin()
        let whole = Data((0..<900_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        node.answers { exchange in
            guard exchange.path != "/bytes/broken" else {
                try await exchange.begin(200, ["Content-Type": "application/octet-stream"], length: 100)
                try await exchange.write(Data(count: 40))
                return exchange.breakOff()
            }
            try await exchange.begin(206, ["Content-Type": "application/octet-stream"], length: whole.count)
            for start in stride(from: 0, to: whole.count, by: 50_000) {
                try await exchange.write(whole[start..<min(start + 50_000, whole.count)])
            }
        }
        call(1, for: parent, "bytes", "GET", "/bytes/a", headers: #"[["range","bytes=0-899999"]]"#, most: 900_000, stream: true)
        let head = try await answer()["result"]
        XCTAssertEqual(head?["status"], 206)
        XCTAssertNil(head?["body_base64"])
        var received = Data()
        while true {
            let (kind, rest) = try await stream(of: 1)
            guard kind == CoreFrame.data else {
                XCTAssertEqual(kind, CoreFrame.end)
                break
            }
            received += rest
            credit(1, UInt32(rest.count))
        }
        XCTAssertEqual(received, whole)

        call(2, for: parent, "bytes", "GET", "/bytes/a", most: 100, stream: true)
        _ = try await answer()
        var (kind, rest) = try await stream(of: 2)
        XCTAssertEqual(kind, CoreFrame.abort)
        XCTAssertTrue(String(decoding: rest, as: UTF8.self).contains("too_large"), String(decoding: rest, as: UTF8.self))

        call(3, for: parent, "bytes", "GET", "/bytes/broken", most: 100, stream: true)
        _ = try await answer()
        repeat { (kind, rest) = try await stream(of: 3) } while kind == CoreFrame.data
        XCTAssertEqual(kind, CoreFrame.abort)
    }

    /// The engine sends an upload's body, and the app hands it to the node.
    private func upload(_ id: Int, for parent: UInt64, length: Int) async throws -> UInt64 {
        call(
            id, for: parent, "bytes_up", "POST", "/bytes", headers: #"[["content-type","application/octet-stream"]]"#,
            body: #"{"stream":\#(length)}"#
        )
        let ask = try await answer()
        XCTAssertEqual(ask["method"], "swarm.body")
        XCTAssertEqual(ask["params"], ["for": .number(Double(id))])
        XCTAssertEqual(ask["context"]?["caller"], "shell")
        guard case .number(let number)? = ask["id"] else { throw NeverCame() }
        engine.answer(UInt64(number), #""result":{"bytes":\#(length)}"#)
        return UInt64(number)
    }

    func testAnUploadGoesToTheNodeAsItComes() async throws {
        let parent = try await begin()
        let taken = Shared(Data())
        node.answers { exchange in
            XCTAssertEqual(exchange.headers["content-length"], "600000")
            let body = try await exchange.body()
            taken.now = body
            try await exchange.answer(201, ["Content-Type": "application/json"], "{}")
        }
        let whole = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let body = try await upload(1, for: parent, length: whole.count)
        var (sent, allowed) = (0, CoreFrame.window)
        while sent < whole.count {
            while allowed == 0 {
                let (kind, rest) = try await stream(of: body)
                XCTAssertEqual(kind, CoreFrame.streamCredit)
                allowed += Int(rest.reduce(0) { $0 << 8 | UInt32($1) })
            }
            let count = min(allowed, CoreFrame.maxData, whole.count - sent)
            engine.send(CoreFrame.data, CoreFrame.stream(body, whole[sent..<(sent + count)]))
            (sent, allowed) = (sent + count, allowed - count)
        }
        engine.send(CoreFrame.end, CoreFrame.stream(body, Data()))
        var frame = try await engine.nextFrame(line: #line)
        while frame.kind == CoreFrame.streamCredit { frame = try await engine.nextFrame(line: #line) }
        let reply = try XCTUnwrap(JSONValue(text: String(decoding: frame.payload, as: UTF8.self)))
        XCTAssertEqual(reply["result"]?["status"], 201)
        XCTAssertEqual(taken.now, whole)
    }

    /// The node says no before it has read it all. After the engine has that
    /// answer it must hear nothing more about the body.
    func testANodeMayAnswerBeforeItHasItAll() async throws {
        let parent = try await begin()
        node.answers { exchange in
            _ = try await exchange.next()
            try await exchange.answer(413, [:], "too much")
            // It doesn't hang up before iOS does: that would lose the answer.
            while try await exchange.next() != nil {}
        }
        let body = try await upload(1, for: parent, length: 5_000_000)
        // iOS sees the answer while there is more to send.
        var allowed = CoreFrame.window
        var frame: CoreFrame
        repeat {
            for _ in 0..<(allowed / CoreFrame.maxData) {
                engine.send(CoreFrame.data, CoreFrame.stream(body, Data(count: CoreFrame.maxData)))
            }
            frame = try await engine.nextFrame(line: #line)
            allowed = frame.payload.dropFirst(8).prefix(4).reduce(0) { $0 << 8 | Int($1) }
        } while frame.kind != CoreFrame.message
        // The engine's own stream is cancelled, and then the answer comes.
        var texts = [String(decoding: frame.payload, as: UTF8.self)]
        while JSONValue(text: texts.last!)?["result"] == nil { texts.append(try await engine.next()) }
        XCTAssertEqual(JSONValue(text: texts.last!)?["result"]?["status"], 413, "\(texts)")
        XCTAssertEqual(texts.count, 2, "\(texts)")
        XCTAssertEqual(JSONValue(text: texts[0])?["type"], "cancel", texts[0])
        engine.send(CoreFrame.data, CoreFrame.stream(body, Data(count: 1000)))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(engine.unread.count, 0)
        XCTAssertFalse(engine.hasClosed)
    }

    func testAnUploadTheEngineBreaksOffIsNone() async throws {
        let parent = try await begin()
        let (got, isOver) = (Shared(0), Shared(false))
        node.answers { exchange in
            do { while let piece = try await exchange.next() { got.now += piece.count } } catch { isOver.now = true }
            throw NeverCame()
        }
        let body = try await upload(1, for: parent, length: 200_000)
        engine.send(CoreFrame.data, CoreFrame.stream(body, Data(count: CoreFrame.maxData)))
        engine.send(CoreFrame.data, CoreFrame.stream(body, Data(count: CoreFrame.maxData)))
        try await waitUntil { got.now > 0 }
        engine.send(CoreFrame.abort, CoreFrame.stream(body, Data(#"{"code":"failed","message":"no"}"#.utf8)))
        var frame = try await engine.nextFrame(line: #line)
        while frame.kind == CoreFrame.streamCredit { frame = try await engine.nextFrame(line: #line) }
        let text = String(decoding: frame.payload, as: UTF8.self)
        XCTAssertNotNil(JSONValue(text: text)?["result"]?["failed"], text)
        try await waitUntil { isOver.now }
        XCTAssertLessThan(got.now, 200_000)
    }

    func testPartsAreGivenOnce() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let bytes = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let parent = try await begin([
            .data(bytes), .file(file, length: bytes.count), .page(length: bytes.count) { bytes.dropFirst($0).prefix($1) },
            // Files that have become shorter or longer, and a page that
            // hasn't what it said.
            .file(file, length: 200_000), .file(file, length: 149_999), .page(length: 200_000) { bytes.dropFirst($0).prefix($1) },
        ])
        for part in 0..<6 {
            let (id, isWhole) = (part + 1, part < 3), length = [150_000, 150_000, 150_000, 200_000, 149_999, 200_000][part]
            engine.ask(id, "shell.swarm_part", #"{"for":\#(parent),"part":\#(part)}"#)
            let head = try await answer()["result"]
            XCTAssertEqual(head, ["bytes": .number(Double(length))])
            var received = Data()
            while true {
                let (kind, rest) = try await stream(of: UInt64(id))
                guard kind == CoreFrame.data else {
                    XCTAssertEqual(kind, isWhole ? CoreFrame.end : CoreFrame.abort, "\(part)")
                    break
                }
                received += rest
                credit(UInt64(id), UInt32(rest.count))
            }
            if isWhole { XCTAssertEqual(received, bytes, "\(part)") }
        }
        engine.ask(7, "shell.swarm_part", #"{"for":\#(parent),"part":0}"#)
        let again = try await answer()["error"]
        XCTAssertEqual(again?["data"]?["rule"], "count")
    }

    // MARK: - Is it there

    func testANodeOnItsWayIsWaitedFor() async throws {
        let parent = try await begin()
        phase.now = .comingUp
        engine.ask(1, "shell.swarm_ready", #"{"for":\#(parent),"check":"reachable"}"#)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(engine.unread.count, 0)
        phase.now = .ready
        var reply = try await answer()["result"]
        XCTAssertEqual(reply, ["ok": true])
        XCTAssertEqual(node.seen, ["GET /node"])

        phase.now = .comingUp
        engine.ask(2, "shell.swarm_ready", #"{"for":\#(parent),"check":"publish"}"#)
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["ok": false, "reason": "node-not-ready"])

        phase.now = .ready
        whyNot.now = "no-usable-stamps"
        engine.ask(3, "shell.swarm_ready", #"{"for":\#(parent),"check":"publish"}"#)
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["ok": false, "reason": "no-usable-stamps"])
        engine.ask(4, "shell.swarm_ready", #"{"for":\#(parent),"check":"capabilities"}"#)
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["ok": false, "reason": "no-usable-stamps", "pss_history": true])

        node.answers { try await $0.answer(200, [:], "not json") }
        engine.ask(5, "shell.swarm_ready", #"{"for":\#(parent),"check":"subscribe"}"#)
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["ok": false, "reason": "node-stopped"])
    }

    // MARK: - Subscriptions and manifests

    func testASubscriptionIsThePagesOrNobodys() async throws {
        let gate = Gate()
        let parent = try await begin(subscriber: .init { kind, topic, history in
            switch topic {
            case "full": throw SwarmSubscriptionFailure(reason: "too_many_subscriptions", message: "enough")
            case "broken": throw NeverCame()
            case "late": await gate.wait()
            default: break
            }
            return "\(kind)-\(topic)-\(history)"
        })
        func subscribe(_ id: Int, _ topic: String) {
            engine.ask(id, "shell.swarm_subscribe", #"{"for":\#(parent),"kind":"pss","key":"\#(topic)","history":true}"#)
        }
        subscribe(1, "a")
        var reply = try await answer()["result"]
        XCTAssertEqual(reply, ["id": "pss-a-true"])
        subscribe(2, "full")
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["failed": ["reason": "too_many_subscriptions", "message": "enough"]])
        subscribe(3, "broken")
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["failed": ["message": "Subscription failed"]])
        // The page has left while it was opened: nobody would close it.
        subscribe(4, "late")
        engine.message(#"{"type":"cancel","id":4}"#)
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        try await waitUntil { self.closed.now == ["pss-late-true"] }
        engine.ask(5, "shell.swarm_unsubscribe", #"{"id":"pss-a-true"}"#)
        var text = try await answer()
        if text["id"] == 4 { text = try await answer() }
        XCTAssertEqual(text["result"], [:])
        XCTAssertEqual(closed.now, ["pss-late-true", "pss-a-true"])
    }

    func testAManifestIsReadForItsCheck() async throws {
        let parent = try await begin(manifest: { url in
            guard url.host() == "site.eth" else { throw NeverCame() }
            return (200, Data("{}".utf8))
        })
        engine.ask(1, "shell.swarm_manifest", #"{"for":\#(parent),"url":"bzz://site.eth/swarm-manifest.json"}"#)
        var reply = try await answer()["result"]
        XCTAssertEqual(reply, ["status": 200, "body_base64": "e30="])
        engine.ask(2, "shell.swarm_manifest", #"{"for":\#(parent),"url":"bzz://other.eth/swarm-manifest.json"}"#)
        reply = try await answer()["result"]
        XCTAssertEqual(reply, ["failed": true])
    }

    // MARK: - All the calls there are

    /// One call of each form, as the engine's own tests have recorded them
    /// from the desktop (freedom-core's `vectors/swarm-grammar.json`): each
    /// is one the app makes, and by its own form alone.
    func testEveryCallHasItsForm() throws {
        let a = String(repeating: "a1", count: 32), o = "6fac4d18c912343bf86fa7049364dd4e424ab9c0"
        let calls: [SwarmForm: (String, String)] = [
            .chunk: ("GET", "/chunks/\(a)"), .bytes: ("GET", "/bytes/\(a)"), .feed_head: ("GET", "/feeds/\(o)/\(a)"),
            .tag: ("GET", "/tags/101"), .addresses: ("GET", "/addresses"), .health: ("GET", "/health"),
            .stamps: ("GET", "/stamps"), .stamp: ("GET", "/stamps/\(a)"), .bzz_file: ("POST", "/bzz"),
            .bzz_tar: ("POST", "/bzz"), .bytes_up: ("POST", "/bytes"), .chunk_up: ("POST", "/chunks"),
            .soc_up: ("POST", "/soc/\(o)/\(a)"), .feed_manifest: ("POST", "/feeds/\(o)/\(a)"),
            .pss_send: ("POST", "/pss/send/\(a)/abcd"), .act_bytes: ("GET", "/bytes/\(a)"),
            .act_bzz: ("GET", "/bzz/\(a)/docs/a%20b/%C3%BC.txt"), .storage_connect: ("POST", "/v0/storage/connect"),
        ]
        XCTAssertEqual(Set(calls.keys), Set(SwarmForm.allCases))
        let gateway = SwarmGateway()
        for (form, (method, path)) in calls {
            XCTAssertTrue(form.fits(method, path), form.rawValue)
            XCTAssertEqual(try gateway.request(method, path).url?.absoluteString, "http://127.0.0.1:1633\(path)")
            let alike: Set<SwarmForm> = switch form {
            case .bytes, .act_bytes: [.bytes, .act_bytes]
            case .bzz_file, .bzz_tar: [.bzz_file, .bzz_tar]
            default: [form]
            }
            XCTAssertEqual(Set(SwarmForm.allCases.filter { $0.fits(method, path) }), alike, form.rawValue)
        }
        for path in ["chunks/a", "/chunks/a b", "@elsewhere/", "0/chunks/a"] {
            XCTAssertThrowsError(try gateway.request("GET", path), path)
        }
    }
}
