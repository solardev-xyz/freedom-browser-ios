@testable import CoreKit
@testable import Freedom
import XCTest

nonisolated func waitUntil(
    line: UInt = #line, _ holds: () async -> Bool
) async throws {
    for _ in 0..<5000 {
        if await holds() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    XCTFail("never came true", line: line)
    throw NeverCame()
}

nonisolated struct NeverCame: Error {}

/// What a test and the code it tests both look at.
nonisolated final class Shared<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    var now: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Lets nobody through before it is opened, cancelled or not.
nonisolated final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    var isOpen: Bool { lock.withLock { opened } }
    func open() { lock.withLock { opened = true } }
    func wait() async {
        while !isOpen { await Task { try? await Task.sleep(for: .milliseconds(2)) }.value }
    }
}

/// An engine that does what a test says. It answers `core.hello` by itself.
/// What the app sends is read in its order.
nonisolated final class ScriptedEngine: CoreLink, @unchecked Sendable {
    let number: UInt64 = 0
    private let lock = NSCondition()
    private var frames: [CoreFrame] = []
    private var events: (@Sendable (CoreLinkEvent) -> Void)?
    private var closed = false
    private(set) var sentWhileClosed = 0
    private var heldKind: UInt8?
    private var isHeld = false
    private let closes: Bool
    private let hello: String

    init(
        closes: Bool = true,
        hello: String = #""result":{"protocol":2,"core_version":"1","capabilities":["fragments","streams"],"old_app":"open"}"#
    ) {
        self.closes = closes
        self.hello = hello
    }

    func session(
        _ handlers: [String: CoreSession.Handler] = [:], events: AsyncStream<CoreEvent>.Continuation? = nil,
        tick: Duration = .seconds(1)
    ) async throws -> CoreSession {
        let profile = CoreProfile(root: URL(filePath: "/x/"), swarmFolder: URL(filePath: "/x/swarm/"), hasOldApp: true)
        return try await CoreSession.open(
            profile, appVersion: "test", handlers: handlers, events: events, tick: tick
        ) { events in
            self.lock.withLock { self.events = events }
            return self
        }
    }

    // CoreLink

    func send(kind: UInt8, _ payload: Data) {
        if kind == CoreFrame.message, let hello = Self.object(payload), hello["method"] as? String == "core.hello" {
            let params = hello["params"] as? [String: Any]
            XCTAssertEqual(params?["grant_root"] as? String, "/x/freedom")
            XCTAssertEqual(params?["swarm_dir"] as? String, "/x/swarm")
            XCTAssertEqual(params?["old_app"] as? Bool, true)
            answer(1, self.hello)
            return
        }
        lock.withLock {
            while kind == heldKind, !closed {
                isHeld = true
                lock.wait()
            }
            isHeld = false
            guard !closed else { return sentWhileClosed += 1 }
            frames.append(CoreFrame(kind: kind, payload: Data(payload)))
        }
    }

    func close() {
        lock.withLock {
            closed = true
            lock.broadcast()
        }
        if closes { end(.closed) }
    }

    // The engine's side

    func send(_ kind: UInt8, _ payload: Data) {
        lock.withLock { events }?(.frame(kind: kind, payload: payload))
    }
    func message(_ json: String) { send(CoreFrame.message, Data(json.utf8)) }
    func answer(_ id: UInt64, _ outcome: String) { message(#"{"type":"response","id":\#(id),\#(outcome)}"#) }
    func ask(_ id: Int, _ method: String, _ params: String = "{}") {
        message(#"{"type":"request","id":\#(id),"method":"\#(method)","params":\#(params)}"#)
    }
    func send(fragments json: String, of id: UInt64) {
        let message = Data(json.utf8)
        send(CoreFrame.begin, Data(#"{"id":\#(id),"bytes":\#(message.count)}"#.utf8))
        for start in stride(from: 0, to: message.count, by: CoreFrame.maxPayload) {
            let end = min(start + CoreFrame.maxPayload, message.count)
            send(end == message.count ? CoreFrame.last : CoreFrame.fragment, message.subdata(in: start..<end))
        }
    }
    func end(_ end: CoreEnd) { lock.withLock { events }?(.ended(end)) }

    /// Keeps the app's next frame of this kind waiting, as a full engine
    /// does, and everything behind it.
    func holdWrites(from kind: UInt8) { lock.withLock { heldKind = kind } }
    func isHolding() async throws { try await waitUntil { self.lock.withLock { self.isHeld } } }
    func releaseWrites() {
        lock.withLock {
            heldKind = nil
            lock.broadcast()
        }
    }

    // What the app did

    var hasClosed: Bool { lock.withLock { closed } }
    func isClosed() async throws { try await waitUntil { self.hasClosed } }
    var unread: [CoreFrame] { lock.withLock { frames } }

    func nextFrame(line: UInt = #line) async throws -> CoreFrame {
        try await waitUntil(line: line) { !self.unread.isEmpty }
        return lock.withLock { frames.removeFirst() }
    }

    /// A large reply, put together again. Nothing may come between.
    func fragments(after first: Data? = nil) async throws -> Data {
        if first == nil {
            let begin = try await nextFrame()
            XCTAssertEqual(begin.kind, CoreFrame.begin)
        }
        var whole = first ?? Data()
        while true {
            let part = try await nextFrame()
            guard [CoreFrame.fragment, CoreFrame.last].contains(part.kind) else { throw NeverCame() }
            whole.append(part.payload)
            guard whole.count <= CoreFrame.maxMessage else { throw NeverCame() }
            if part.kind == CoreFrame.last { return whole }
        }
    }

    func next(line: UInt = #line) async throws -> String {
        let frame = try await nextFrame(line: line)
        XCTAssertEqual(frame.kind, CoreFrame.message)
        return String(decoding: frame.payload, as: UTF8.self)
    }

    /// The ID of the next message, a request of this method.
    func request(_ method: String) async throws -> UInt64 {
        let request = try await Self.object(Data(next().utf8))
        XCTAssertEqual(request?["method"] as? String, method)
        return request?["id"] as? UInt64 ?? 0
    }

    private static func object(_ payload: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    }
}

extension XCTestCase {
    func assertAnswers(_ session: CoreSession, _ engine: ScriptedEngine, line: UInt = #line) async throws {
        let asked = Task { () -> EngineName in try await session.request("alive", deadline: .vault) }
        engine.answer(try await engine.request("alive"), #""result":{"name":"x"}"#)
        let name = try await asked.value
        XCTAssertEqual(name, EngineName(name: "x"), line: line)
    }

    func assertThrows<E: Error & Equatable>(
        _ expected: E, line: UInt = #line, _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("nothing thrown", line: line)
        } catch { XCTAssertEqual(error as? E, expected, line: line) }
    }

    func assertThrows(code: String, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("nothing thrown", line: line)
        } catch { XCTAssertEqual((error as? CoreError)?.code, code, line: line) }
    }
}

private nonisolated struct EngineName: Codable, Equatable { let name: String }
