import CoreKit
import Foundation
import OSLog
import Synchronization

private let log = Logger(subsystem: "com.browser.Freedom", category: "SwarmShell")

/// The Swarm node, as pages find it.
@MainActor
struct SwarmDoor {
    /// Whether it runs, is on its way, or is off.
    var phase: () -> SwarmNodePhase
    /// Why nothing can be published, or nil if it can
    /// (`node-not-ready`, `no-usable-stamps`, …).
    var whyNotPublishing: () -> String?
    /// How long a page's request waits for a node that is on its way.
    var patience = Duration.seconds(30)

    /// Waits for it. A node that is off isn't waited for.
    func opens() async throws -> Bool {
        let end = ContinuousClock.now + patience
        while phase() == .comingUp {
            guard ContinuousClock.now < end else { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
}

/// A request of the app's to the engine that the engine asks things for, by
/// its number: from a page for `window.swarm`, or the app's own.
nonisolated final class SwarmParent: Sendable {
    enum Part: Sendable {
        case data(Data)
        /// A file the app may read as long as the request lives.
        case file(URL, length: Int)
        /// Bytes a page keeps until the engine takes them.
        case page(length: Int, read: @Sendable (_ from: Int, _ count: Int) async throws -> Data)

        var length: Int {
            switch self {
            case .data(let data): data.count
            case .file(_, let length), .page(let length, _): length
            }
        }
    }

    /// Who hears what a subscription brings.
    struct Subscriber: Sendable {
        let open: @Sendable (_ kind: String, _ topic: String, _ history: Bool) async throws -> String
    }

    fileprivate let session: CoreSession
    /// What the params name but don't hold.
    fileprivate let parts: [Part]
    fileprivate let waitsForNode: Bool
    fileprivate let subscriber: Subscriber?
    /// Reads a site's manifest, for a check of it.
    fileprivate let manifest: (@Sendable (URL) async throws -> (status: Int, body: Data))?
    private let asked = Mutex(Set<Int>())

    init(
        session: CoreSession, parts: [Part] = [], waitsForNode: Bool = true, subscriber: Subscriber? = nil,
        manifest: (@Sendable (URL) async throws -> (status: Int, body: Data))? = nil
    ) {
        self.session = session
        self.parts = parts
        self.waitsForNode = waitsForNode
        self.subscriber = subscriber
        self.manifest = manifest
    }

    /// Each part is given once.
    fileprivate func take(_ number: Int) throws -> Part {
        guard parts.indices.contains(number) else { throw CoreBrokenRule("value") }
        guard asked.withLock({ $0.insert(number).inserted }) else { throw CoreBrokenRule("count") }
        return parts[number]
    }
}

/// The requests that are under way.
nonisolated final class SwarmParents: Sendable {
    private let all = Mutex<[UInt64: SwarmParent]>([:])

    /// Does `ask` with a number the engine finds `parent` under, until it is
    /// over.
    func with<Answer>(
        _ parent: SwarmParent, _ ask: (_ begun: @escaping @Sendable (UInt64) -> Void) async throws -> Answer
    ) async throws -> Answer {
        let number = Mutex<UInt64?>(nil)
        defer {
            if let number = number.withLock(\.self) {
                all.withLock { if $0[number] === parent { $0[number] = nil } }
            }
        }
        return try await ask { id in
            number.withLock { $0 = id }
            self.all.withLock { $0[id] = parent }
        }
    }

    fileprivate subscript(number: UInt64) -> SwarmParent {
        get throws {
            guard let parent = all.withLock({ $0[number] }) else { throw CoreBrokenRule("ended") }
            return parent
        }
    }
}

/// What the engine asks the app for about Swarm (freedom-core's design 0015,
/// "Requests the core makes"): the node, the bytes of an upload, and a
/// page's subscriptions.
///
/// Each has an answer for what goes wrong, and the engine takes no other.
nonisolated struct SwarmShell: Sendable {
    let door: SwarmDoor
    let gateway: SwarmGateway
    let parents: SwarmParents
    /// Ends a subscription, wherever it is.
    let unsubscribe: @Sendable (String) async -> Void

    var handlers: [String: CoreSession.Handler] {
        [
            "shell.swarm_ready": { try await ready($0.params()) },
            "shell.swarm_api": { request in
                try await failing(Failed(.error)) { try await call(request.params(), number: request.id) }
            },
            "shell.swarm_part": { try part($0.params()) },
            "shell.swarm_subscribe": { try await subscribe($0.params()) },
            "shell.swarm_unsubscribe": { request in
                let ask: Subscribed = try request.params()
                await unsubscribe(ask.id)
                return CoreSession.Nothing()
            },
            "shell.swarm_manifest": { request in
                try await failing(FailedManifest()) { try await manifest(request.params()) }
            },
        ]
    }

    /// Whatever goes wrong is `answer`, but that the engine wants none any
    /// more, or has broken a rule.
    private func failing(
        _ answer: some Encodable & Sendable, _ work: () async throws -> any Encodable & Sendable
    ) async throws -> any Encodable & Sendable {
        do {
            return try await work()
        } catch let broken as CoreBrokenRule {
            throw broken
        } catch {
            try Task.checkCancellation()
            return (error as? SwarmGateway.Failure).map(Failed.init) ?? answer
        }
    }

    // MARK: - Is it there

    private func ready(_ ask: ReadyAsk) async throws -> Ready {
        // Nobody waits for what is asked for one that has ended: the engine
        // takes it back.
        guard let parent = try? parents[ask.for] else {
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        // The app runs Ant, which has it.
        let mailbox = ask.check == "capabilities" ? true : nil
        if parent.waitsForNode, try await !door.opens() { return Ready(ok: false, reason: "node-not-ready", pss_history: mailbox) }
        let reason: String? = switch ask.check {
        case "publish", "capabilities": await door.whyNotPublishing()
        default: await answers() ? nil : "node-stopped"
        }
        try Task.checkCancellation()
        return Ready(ok: reason == nil, reason: reason, pss_history: mailbox)
    }

    private func answers() async -> Bool {
        guard await door.phase() == .ready, var request = try? gateway.request("GET", "/node") else { return false }
        request.timeoutInterval = 5
        let exchange = gateway.send(request)
        guard let head = try? await exchange.head(), head.isOK,
              let body = try? await exchange.whole(upTo: 64 << 10, into: CoreHTTP.Held()) else { return false }
        return (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) != nil
    }

    // MARK: - The node's API

    private func call(_ ask: CallAsk, number: UInt64) async throws -> any Encodable & Sendable {
        let parent = try parents[ask.for]
        guard let form = SwarmForm(rawValue: ask.form), form.fits(ask.method, ask.path), ask.max_bytes >= 0 else {
            log.fault("the engine asked for what no form has: \(ask.form, privacy: .public)")
            throw CoreBrokenRule("form")
        }
        guard await door.phase() == .ready else { throw SwarmGateway.Failure.stopped }
        var request = try gateway.request(ask.method, ask.path, query: ask.query, headers: ask.headers)
        guard let length = ask.body?.stream else {
            request.httpBody = ask.body?.base64
            return try await answer(to: ask, from: gateway.send(request))
        }
        let (head, body): (BodyHead, CoreBody) = try await parent.session.body(
            "swarm.body", BodyAsk(for: number), for: number
        )
        guard head.bytes == length else { throw SwarmGateway.Failure.error }
        let upload = SwarmUpload(length: length)
        let exchange = gateway.send(request, upload: upload)
        let passing = Task {
            do {
                var passed = 0
                while let piece = try await body.next() {
                    passed += piece.count
                    try await upload.write(piece)
                }
                guard passed == length else { throw SwarmGateway.Failure.error }
                upload.stop()
            } catch {
                // What the node has of it is never the whole.
                upload.stop()
                // Unless it has answered, which is why this was stopped.
                if !Task.isCancelled { exchange.cancel() }
            }
        }
        let failure: Error?
        do {
            _ = try await exchange.head()
            failure = nil
        } catch {
            failure = error
        }
        // One that has answered takes no more, and the engine is told that
        // before it is told the answer.
        passing.cancel()
        await body.stop()
        upload.stop()
        if let failure { throw failure }
        return try await answer(to: ask, from: exchange)
    }

    private func answer(to ask: CallAsk, from exchange: SwarmExchange) async throws -> any Encodable & Sendable {
        let head = try await exchange.head()
        guard head.isOK else {
            let held = CoreHTTP.Held()
            let body = try await exchange.whole(upTo: 8 << 10, cut: true, into: held)
            return Whole(head, body, held)
        }
        let isTooLong = head.length.map { $0 > ask.max_bytes } ?? false
        guard ask.stream else {
            guard !isTooLong else { throw SwarmGateway.Failure.tooLarge }
            let held = CoreHTTP.Held()
            do {
                return Whole(head, try await exchange.whole(upTo: ask.max_bytes, into: held), held)
            } catch let failure as SwarmGateway.Failure where ask.form == "pss_send" && failure == .error {
                // The node has taken the message. Said to have failed, it
                // would be sent again.
                return Whole(head, Data(), held)
            }
        }
        let left = Kept(ask.max_bytes)
        return CoreStreamedReply(StreamHead(head)) {
            guard !isTooLong else { throw CoreStreamError.tooLarge }
            guard let piece = try await exchange.next() else { return nil }
            guard left.change({ $0 -= piece.count; return $0 >= 0 }) else { throw CoreStreamError.tooLarge }
            return piece
        }
    }

    // MARK: - An upload's bytes

    private static let piece = 64 << 10

    private func part(_ ask: PartAsk) throws -> CoreStreamedReply {
        let part = try parents[ask.for].take(ask.part)
        let head = BodyHead(bytes: part.length)
        switch part {
        case .data(let data):
            let rest = Kept(data)
            return CoreStreamedReply(head) {
                rest.change { rest in
                    let piece = rest.prefix(Self.piece)
                    rest = rest.dropFirst(Self.piece)
                    return piece.isEmpty ? nil : piece
                }
            }
        case .file(let file, let length):
            let reading = Result { try FileHandle(forReadingFrom: file) }
            let left = Kept(length)
            return CoreStreamedReply(head) {
                try left.change { left in
                    guard let piece = try? reading.get().read(upToCount: max(1, min(left, Self.piece))) ?? Data(),
                          // One that has become shorter, or longer, isn't
                          // what the head says.
                          piece.isEmpty == (left == 0) else { throw CoreStreamError.unreadable }
                    left -= piece.count
                    return piece.isEmpty ? nil : piece
                }
            }
        case .page(let length, let read):
            let from = Kept(0)
            return CoreStreamedReply(head) {
                let start = from.change(\.self)
                guard start < length else { return nil }
                let count = min(length - start, 4 * Self.piece), piece = try await read(start, count)
                guard piece.count == count else { throw CoreStreamError.failed }
                from.change { $0 += count }
                return piece
            }
        }
    }

    // MARK: - Subscriptions

    private func subscribe(_ ask: SubscribeAsk) async throws -> any Encodable & Sendable {
        guard let subscriber = (try? parents[ask.for])?.subscriber else {
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        }
        let id: String
        do {
            id = try await subscriber.open(ask.kind, ask.key, ask.history)
        } catch {
            try Task.checkCancellation()
            return NotSubscribed(failed: .init(error))
        }
        guard !Task.isCancelled else {
            await unsubscribe(id)
            throw CancellationError()
        }
        return Subscribed(id: id)
    }

    // MARK: - A site's manifest

    private func manifest(_ ask: ManifestAsk) async throws -> any Encodable & Sendable {
        guard let read = try parents[ask.for].manifest else { throw CoreBrokenRule("form") }
        let (status, body) = try await read(ask.url)
        return Manifest(status: status, body_base64: body)
    }
}

/// What a stream keeps from one piece to the next.
nonisolated private final class Kept<Value: Sendable>: Sendable {
    private let value: Mutex<Value>

    init(_ value: Value) { self.value = Mutex(value) }

    func change<Answer: Sendable>(_ change: (inout sending Value) throws -> sending Answer) rethrows -> Answer {
        try value.withLock(change)
    }
}

/// The calls of the node's API that the engine makes. Whatever else there
/// is, it has no use for.
nonisolated enum SwarmForm: String, CaseIterable {
    case chunk, bytes, feed_head, tag, addresses, health, stamps, stamp
    case bzz_file, bzz_tar, bytes_up, chunk_up, soc_up, feed_manifest, pss_send
    case act_bytes, act_bzz, storage_connect

    private var target: (method: String, path: String) {
        switch self {
        case .chunk: ("GET", "/chunks/")
        case .bytes, .act_bytes: ("GET", "/bytes/")
        case .feed_head: ("GET", "/feeds/")
        case .tag: ("GET", "/tags/")
        case .addresses: ("GET", "/addresses")
        case .health: ("GET", "/health")
        case .stamps: ("GET", "/stamps")
        case .stamp: ("GET", "/stamps/")
        case .act_bzz: ("GET", "/bzz/")
        case .bzz_file, .bzz_tar: ("POST", "/bzz")
        case .bytes_up: ("POST", "/bytes")
        case .chunk_up: ("POST", "/chunks")
        case .soc_up: ("POST", "/soc/")
        case .feed_manifest: ("POST", "/feeds/")
        case .pss_send: ("POST", "/pss/send/")
        case .storage_connect: ("POST", "/v0/storage/connect")
        }
    }

    func fits(_ method: String, _ path: String) -> Bool {
        // One that ends in a slash is of something it names.
        method == target.method && (
            target.path.hasSuffix("/") ? path.hasPrefix(target.path) && path != target.path : path == target.path
        )
    }
}

// MARK: - Messages

nonisolated private struct ReadyAsk: Decodable { let `for`: UInt64; let check: String }

nonisolated private struct Ready: Encodable, Sendable {
    let ok: Bool
    let reason: String?
    let pss_history: Bool?
}

nonisolated private struct CallAsk: Decodable, Sendable {
    struct Body: Decodable { let base64: Data?; let stream: Int? }

    let `for`: UInt64
    let form, method, path: String
    let query, headers: [[String]]
    let body: Body?
    let max_bytes: Int
    let stream: Bool
}

nonisolated private struct BodyAsk: Encodable, Sendable { let `for`: UInt64 }
nonisolated private struct BodyHead: Codable, Sendable { let bytes: Int }

nonisolated private struct StreamHead: Encodable, Sendable {
    let status: Int
    let status_text: String
    let headers: [[String]]

    init(_ head: SwarmGateway.Head) { (status, status_text, headers) = (head.status, head.reason, head.headers) }
}

nonisolated private struct Whole: Encodable, Sendable {
    let status: Int
    let status_text: String
    let headers: [[String]]
    let body_base64: Data
    /// Until it is written.
    private let held: CoreHTTP.Held

    private enum CodingKeys: CodingKey { case status, status_text, headers, body_base64 }

    init(_ head: SwarmGateway.Head, _ body: Data, _ held: CoreHTTP.Held) {
        (status, status_text, headers) = (head.status, head.reason, head.headers)
        body_base64 = body
        self.held = held
    }
}

nonisolated private struct Failed: Encodable, Sendable {
    let failed: String

    init(_ failure: SwarmGateway.Failure) { failed = failure.rawValue }
}

nonisolated private struct PartAsk: Decodable { let `for`: UInt64; let part: Int }

nonisolated private struct SubscribeAsk: Decodable {
    let `for`: UInt64
    let kind, key: String
    let history: Bool
}

nonisolated private struct Subscribed: Codable, Sendable { let id: String }

nonisolated private struct NotSubscribed: Encodable, Sendable {
    struct Why: Encodable {
        let reason: String?
        let message: String

        init(_ error: Error) {
            let words = error as? SwarmSubscriptionFailure
            (reason, message) = (words?.reason, words?.message ?? "Subscription failed")
        }
    }

    let failed: Why
}

/// Why there is no subscription, as a page is told.
nonisolated struct SwarmSubscriptionFailure: Error, Equatable {
    let reason: String?
    let message: String
}

nonisolated private struct ManifestAsk: Decodable { let `for`: UInt64; let url: URL }

nonisolated private struct Manifest: Encodable, Sendable {
    let status: Int
    let body_base64: Data
}

nonisolated private struct FailedManifest: Encodable, Sendable { let failed = true }
