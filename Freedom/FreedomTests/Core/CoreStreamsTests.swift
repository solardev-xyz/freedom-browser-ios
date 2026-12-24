@testable import CoreKit
import XCTest

/// Bodies between the app and a scripted engine, in both directions
/// (freedom-core's designs 0007 and 0015, Streams).
final class CoreStreamsTests: XCTestCase {
    private typealias Nothing = CoreSession.Nothing
    private nonisolated struct Head: Codable, Equatable { let bytes: Int }

    /// Hands out its pieces one by one, and says how many were taken.
    private actor Pieces {
        private var pieces: [Data]
        private let error: (any Error)?
        private(set) var taken = 0
        init(_ sizes: [Int], then error: (any Error)? = nil) {
            pieces = sizes.enumerated().map { Data(repeating: UInt8($0.offset), count: $0.element) }
            self.error = error
        }
        func next() throws -> Data? {
            if pieces.isEmpty, let error { throw error }
            taken += 1
            return pieces.isEmpty ? nil : pieces.removeFirst()
        }
    }

    private func body(_ engine: ScriptedEngine, of id: UInt64) async throws -> (CoreFrame, Data) {
        let frame = try await engine.nextFrame()
        guard frame.kind != CoreFrame.message else { XCTFail(String(decoding: frame.payload, as: UTF8.self)); throw NeverCame() }
        let (stream, rest) = try CoreFrame.read(stream: frame.payload)
        XCTAssertEqual(stream, id)
        return (frame, rest)
    }

    private func credit(_ id: UInt64, _ bytes: UInt32) -> Data {
        CoreFrame.stream(id, withUnsafeBytes(of: bytes.bigEndian) { Data($0) })
    }

    // MARK: - From the app

    /// No more than a window is on its way, whatever there is to send.
    func testABodyGoesOutAsTheEngineTakesIt() async throws {
        let engine = ScriptedEngine()
        let pieces = Pieces([100, 200_000, 5])
        let session = try await engine.session([
            "shell.swarm_part": { _ in CoreStreamedReply(Head(bytes: 200_105)) { try await pieces.next() } },
        ])
        engine.ask(1, "shell.swarm_part")
        let head = try await engine.next()
        XCTAssertTrue(head.contains(#""result":{"bytes":200105}"#), head)
        var received = Data()
        func take(_ count: Int) async throws {
            for _ in 0..<count {
                let (frame, rest) = try await body(engine, of: 1)
                XCTAssertEqual(frame.kind, CoreFrame.data)
                XCTAssertLessThanOrEqual(rest.count, CoreFrame.maxData)
                received.append(rest)
            }
        }
        try await take(3)
        XCTAssertEqual(received.count, CoreFrame.window)
        try await assertAnswers(session, engine)
        XCTAssertEqual(engine.unread, [], "the window is full")
        let taken = await pieces.taken
        XCTAssertEqual(taken, 2)

        engine.send(CoreFrame.streamCredit, credit(1, 10))
        try await take(1)
        XCTAssertEqual(received.count, CoreFrame.window + 10)
        engine.send(CoreFrame.streamCredit, credit(1, UInt32(CoreFrame.window)))
        while received.count < 200_105 { try await take(1) }
        XCTAssertEqual(received, Data(repeating: 0, count: 100) + Data(repeating: 1, count: 200_000) + Data(repeating: 2, count: 5))
        let (end, rest) = try await body(engine, of: 1)
        XCTAssertEqual([end.kind, UInt8(rest.count)], [CoreFrame.end, 0])
        engine.send(CoreFrame.streamCredit, credit(1, 5)) // too late, and harmless
        try await assertAnswers(session, engine)
    }

    func testABodyThatBreaksOff() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session([
            "shell.known": { _ in
                let pieces = Pieces([1], then: CoreStreamError.tooLarge)
                return CoreStreamedReply(Head(bytes: 1)) { try await pieces.next() }
            },
            "shell.other": { _ in CoreStreamedReply(Head(bytes: 1)) { throw URLError(.timedOut) } },
        ])
        for (id, method, code) in [(1, "shell.known", "too_large"), (2, "shell.other", "body_stream_error")] as [(Int, String, String)] {
            engine.ask(id, method)
            _ = try await engine.next()
            var (frame, rest) = try await body(engine, of: UInt64(id))
            if frame.kind == CoreFrame.data { (frame, rest) = try await body(engine, of: UInt64(id)) }
            XCTAssertEqual(frame.kind, CoreFrame.abort)
            XCTAssertEqual(try CoreStreamError(json: rest).code, code)
        }
        try await assertAnswers(session, engine)
    }

    /// What hasn't left when the engine cancels never does.
    func testTheEngineCancelsABody() async throws {
        let engine = ScriptedEngine()
        let stopped = Gate()
        let pieces = Pieces([CoreFrame.maxData, CoreFrame.maxData])
        let session = try await engine.session([
            "shell.swarm_part": { _ in
                CoreStreamedReply(Head(bytes: 1)) {
                    if let piece = try await pieces.next() { return piece }
                    defer { stopped.open() }
                    try await Task.sleep(for: .seconds(60))
                    return nil
                }
            },
        ])
        engine.holdWrites(from: CoreFrame.data)
        engine.ask(1, "shell.swarm_part")
        _ = try await engine.next()
        try await engine.isHolding()
        try await waitUntil { await pieces.taken == 3 }
        engine.message(#"{"type":"cancel","id":1}"#)
        try await waitUntil { stopped.isOpen }
        engine.releaseWrites()
        let first = try await body(engine, of: 1).0
        XCTAssertEqual(first.kind, CoreFrame.data, "it was on its way")
        let (abort, rest) = try await body(engine, of: 1)
        XCTAssertEqual(abort.kind, CoreFrame.abort)
        XCTAssertEqual(try CoreStreamError(json: rest), .cancelled)
        engine.message(#"{"type":"cancel","id":1}"#)
        try await assertAnswers(session, engine)
    }

    /// Also when the app has nothing more to send: its end is still waiting.
    func testTheEngineCancelsABodyBeforeItsEnd() async throws {
        let engine = ScriptedEngine()
        let pieces = Pieces([CoreFrame.maxData, CoreFrame.maxData])
        let session = try await engine.session([
            "shell.swarm_part": { _ in CoreStreamedReply(Head(bytes: 1)) { try await pieces.next() } },
        ])
        engine.holdWrites(from: CoreFrame.data)
        engine.ask(1, "shell.swarm_part")
        _ = try await engine.next()
        try await engine.isHolding()
        try await waitUntil { await session.outbox.waiting == 2 }
        engine.message(#"{"type":"cancel","id":1}"#)
        try await waitUntil { await session.outbox.waiting == 1 }
        engine.releaseWrites()
        let first = try await body(engine, of: 1).0
        XCTAssertEqual(first.kind, CoreFrame.data, "it was on its way")
        let (abort, rest) = try await body(engine, of: 1)
        XCTAssertEqual(abort.kind, CoreFrame.abort)
        XCTAssertEqual(try CoreStreamError(json: rest), .cancelled)
        // One whose end has left is over.
        engine.message(#"{"type":"cancel","id":1}"#)
        try await assertAnswers(session, engine)
    }

    // MARK: - From the engine

    private func open(_ session: CoreSession, _ engine: ScriptedEngine) async throws -> (UInt64, CoreBody) {
        let asked = Task { () -> (Head, CoreBody) in
            let (head, body): (Head, CoreBody) = try await session.body("swarm.body", Nothing(), for: 0)
            return (head, body)
        }
        let id = try await engine.request("swarm.body")
        engine.answer(id, #""result":{"bytes":7}"#)
        let (head, body) = try await asked.value
        XCTAssertEqual(head, Head(bytes: 7))
        return (id, body)
    }

    func testAnUploadsBodyIsReadAsItArrives() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let (id, body) = try await open(session, engine)
        engine.send(CoreFrame.data, CoreFrame.stream(id, Data("ab".utf8)))
        engine.send(CoreFrame.data, CoreFrame.stream(id, Data("cd".utf8)))
        var read = Data()
        while read.count < 4 {
            let piece = try await body.next()
            read += try XCTUnwrap(piece)
            let (credit, rest) = try await self.body(engine, of: id)
            XCTAssertEqual([credit.kind, rest.last], [CoreFrame.streamCredit, UInt8(piece!.count)])
        }
        XCTAssertEqual(read, Data("abcd".utf8))
        let late = Task { try await body.next() }
        try await assertAnswers(session, engine)
        engine.send(CoreFrame.data, CoreFrame.stream(id, Data("efg".utf8)))
        let piece = try await late.value
        XCTAssertEqual(piece, Data("efg".utf8))
        _ = try await self.body(engine, of: id)
        engine.send(CoreFrame.end, CoreFrame.stream(id))
        let end = try await body.next()
        XCTAssertNil(end)
        try await assertAnswers(session, engine)
    }

    func testAnUploadsBodyThatBreaksOff() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let (id, body) = try await open(session, engine)
        engine.send(CoreFrame.data, CoreFrame.stream(id, Data("ab".utf8)))
        engine.send(CoreFrame.abort, CoreFrame.stream(id, Data(#"{"code":"internal","message":"x"}"#.utf8)))
        // By then it has all of that.
        try await assertAnswers(session, engine)
        await assertThrows(try CoreStreamError(json: Data(#"{"code":"internal","message":"x"}"#.utf8))) { _ = try await body.next() }
    }

    /// The engine hears it, and what it had sent by then harms nobody.
    func testNobodyReadsOn() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        for isCancelled in [true, false] {
            var (id, body): (UInt64, CoreBody?) = try await open(session, engine)
            if isCancelled {
                let reader = Task { [body] in try await body?.next() }
                try await Task.sleep(for: .milliseconds(20))
                reader.cancel()
                do {
                    _ = try await reader.value
                    XCTFail("nothing came")
                } catch is CancellationError {}
            }
            body = nil
            let cancel = try await engine.next()
            XCTAssertEqual(cancel, #"{"type":"cancel","id":\#(id)}"#)
            engine.send(CoreFrame.data, CoreFrame.stream(id, Data("ab".utf8)))
            engine.send(CoreFrame.abort, CoreFrame.stream(id, Data(#"{"code":"cancelled","message":""}"#.utf8)))
            try await assertAnswers(session, engine)
        }
    }

    func testTheEndOfTheRunEndsBodies() async throws {
        let engine = ScriptedEngine()
        let pieces = Pieces([CoreFrame.window, 1])
        let session = try await engine.session([
            "shell.swarm_part": { _ in CoreStreamedReply(Head(bytes: 1)) { try await pieces.next() } },
        ])
        let (_, body) = try await open(session, engine)
        engine.ask(1, "shell.swarm_part")
        try await waitUntil { engine.unread.count == 3 }
        let reader = Task { try await body.next() }
        try await Task.sleep(for: .milliseconds(20))
        engine.end(.failed)
        await assertThrows(CoreEnd.failed) { _ = try await reader.value }
        await assertThrows(CoreEnd.failed) { _ = try await body.next() }
    }

    func testBodiesThatBreakTheProtocol() async throws {
        let long = Data(repeating: 0, count: CoreFrame.maxData + 1)
        let broken: [(String, (ScriptedEngine, UInt64) -> Void)] = [
            ("nothing in it", { $0.send(CoreFrame.data, CoreFrame.stream($1)) }),
            ("too much in one", { $0.send(CoreFrame.data, CoreFrame.stream($1, long)) }),
            ("more than a window", { engine, id in
                for _ in 0..<3 { engine.send(CoreFrame.data, CoreFrame.stream(id, long.dropLast())) }
            }),
            ("nobody's", { $0.send(CoreFrame.data, CoreFrame.stream($1 + 1, Data("x".utf8))) }),
            ("an end with something in it", { $0.send(CoreFrame.end, CoreFrame.stream($1, Data("x".utf8))) }),
            ("two ends", { engine, id in for _ in 0..<2 { engine.send(CoreFrame.end, CoreFrame.stream(id)) } }),
            ("credit for a request that wasn't", { [self] in $0.send(CoreFrame.streamCredit, credit($1, 1)) }),
            ("no number", { engine, _ in engine.send(CoreFrame.end, Data("x".utf8)) }),
        ]
        for (what, send) in broken {
            let engine = ScriptedEngine()
            let session = try await engine.session()
            let (id, body) = try await open(session, engine)
            send(engine, id)
            let end = await session.ended()
            XCTAssertEqual(end, .protocolError, what)
            _ = body
        }
        // More than it was sent.
        let engine = ScriptedEngine()
        let session = try await engine.session([
            "shell.swarm_part": { _ in
                CoreStreamedReply(Head(bytes: 1)) {
                    try await Task.sleep(for: .seconds(60))
                    return nil
                }
            },
        ])
        engine.ask(1, "shell.swarm_part")
        _ = try await engine.next()
        engine.send(CoreFrame.streamCredit, credit(1, 1))
        let end = await session.ended()
        XCTAssertEqual(end, .protocolError)
    }

    // MARK: - How long it may take

    /// It is told apart from one that hangs by what the engine does.
    func testAnUploadTakesItsTime() async throws {
        let engine = ScriptedEngine(closes: false)
        let done = Gate()
        let session = try await engine.session(
            ["shell.swarm_api": { _ in
                await done.wait()
                return Nothing()
            }],
            tick: .milliseconds(1)
        )
        let numbers = AsyncStream.makeStream(of: UInt64.self)
        let asked = Task { () -> Nothing in
            try await session.request("swarm.publish", as: .shell, deadline: .progress) { numbers.continuation.yield($0) }
        }
        let id = try await engine.request("swarm.publish")
        let begun = await numbers.stream.first { _ in true }
        XCTAssertEqual(begun, id)
        engine.ask(1, "shell.swarm_api", #"{"for":\#(id)}"#)
        try await waitUntil { await session.ticks > 200 }
        done.open()
        _ = try await engine.next()
        engine.answer(id, #""result":{}"#)
        _ = try await asked.value
        let hangs = Task { () -> Nothing in try await session.request("swarm.publish", as: .shell, deadline: .progress) }
        await assertThrows(CoreEnd.hung) { _ = try await hangs.value }
    }

    /// The node may need a while for all it was sent. Its answer ends that.
    func testAnUploadIsWaitedForUntilTheNodeAnswers() async throws {
        let engine = ScriptedEngine(closes: false)
        let done = Gate(), current = Shared<CoreSession?>(nil)
        let session = try await engine.session(
            ["shell.swarm_call": { request in
                let (_, body): (Head, CoreBody) = try await current.now!.body("swarm.body", Nothing(), for: request.id)
                while try await body.next() != nil {}
                await done.wait()
                return Nothing()
            }],
            tick: .milliseconds(1)
        )
        current.now = session
        let asked = Task { () -> Nothing in try await session.request("swarm.publish", as: .shell, deadline: .progress) }
        let id = try await engine.request("swarm.publish")
        engine.ask(1, "shell.swarm_call", #"{"for":\#(id)}"#)
        let body = try await engine.request("swarm.body")
        engine.answer(body, #""result":{"bytes":0}"#)
        engine.send(CoreFrame.end, CoreFrame.stream(body))
        let sent = await session.ticks
        try await waitUntil { await session.ticks > sent + 200 }
        done.open()
        _ = try await engine.next()
        let answered = await session.ticks
        await assertThrows(CoreEnd.hung) { _ = try await asked.value }
        let end = await session.ticks
        XCTAssertLessThan(end, answered + 100)
        current.now = nil
    }

    /// Each piece of it gives it another minute, however many there are.
    func testALongUploadIsWaitedFor() async throws {
        let engine = ScriptedEngine(closes: false)
        let session = try await engine.session(
            ["shell.swarm_part": { _ in CoreStreamedReply(Head(bytes: 1)) { Data(count: CoreFrame.maxData) } }],
            tick: .milliseconds(2)
        )
        let asked = Task { () -> Nothing in try await session.request("swarm.publish", as: .shell, deadline: .progress) }
        let id = try await engine.request("swarm.publish")
        engine.ask(1, "shell.swarm_part", #"{"for":\#(id)}"#)
        _ = try await engine.next()
        for _ in 0..<8 {
            _ = try await body(engine, of: 1)
            let now = await session.ticks
            try await waitUntil { await session.ticks > now + 40 }
            engine.send(CoreFrame.streamCredit, credit(1, UInt32(CoreFrame.maxData)))
        }
        engine.message(#"{"type":"cancel","id":1}"#)
        engine.answer(id, #""result":{}"#)
        _ = try await asked.value
        XCTAssertFalse(engine.hasClosed)
    }

    /// What the app does for it meanwhile, and what the engine does for
    /// others, is no sign of life.
    func testAnUploadThatStandsStill() async throws {
        let current = Shared<CoreSession?>(nil)
        func hangs(_ what: String, _ method: String, _ handler: @escaping CoreSession.Handler, line: UInt = #line) async throws {
            let engine = ScriptedEngine(closes: false)
            let session = try await engine.session(
                [method: handler, "shell.other": { _ in Nothing() }], tick: .milliseconds(1)
            )
            current.now = session
            let asked = Task { () -> Nothing in try await session.request("swarm.publish", as: .shell, deadline: .progress) }
            let id = try await engine.request("swarm.publish")
            // Another one that gets on, and what is for none.
            let other = Task { () -> Nothing in try await session.request("swarm.publish", as: .shell, deadline: .progress) }
            let otherID = try await engine.request("swarm.publish")
            engine.ask(1, method, #"{"for":\#(id)}"#)
            let others = Task {
                for number in 2..<1000 {
                    try await Task.sleep(for: .milliseconds(20))
                    engine.ask(number, "shell.other", number.isMultiple(of: 2) ? #"{"for":\#(otherID)}"# : "{}")
                }
            }
            await assertThrows(CoreEnd.hung) { _ = try await asked.value }
            others.cancel()
            _ = await other.result
            let ticks = await session.ticks
            XCTAssertLessThan(ticks, 150, what, line: line)
        }
        try await hangs("it takes no more", "shell.swarm_part") { _ in
            CoreStreamedReply(Head(bytes: 1)) { Data(count: CoreFrame.maxData) }
        }
        try await hangs("it doesn't say what to send", "shell.swarm_api") { request in
            let (_, body): (Head, CoreBody) = try await current.now!.body("swarm.body", Nothing(), for: request.id)
            _ = try await body.next()
            return Nothing()
        }
        try await hangs("it has its answer", "shell.swarm_ready") { _ in Nothing() }
        try await hangs("it has the node's whole answer", "shell.swarm_api") { _ in Nothing() }
        current.now = nil
    }
}
