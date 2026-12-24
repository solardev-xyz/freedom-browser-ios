import Foundation
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "Core")

/// How long the engine may take for a request, as its table of methods says
/// (`protocol/schema.json`). It keeps to that by itself and always answers.
/// The session only has to tell an engine that hangs from one at work.
public struct CoreDeadline: Sendable {
    /// Answered at once: a method without a deadline.
    public static let immediate = CoreDeadline(seconds: 0)
    /// `core.hello`: the engine waits 5 s for a profile that something else
    /// holds, and finishes a write that was interrupted.
    static let start = CoreDeadline(seconds: 15)
    /// What works on the vault, and so may wait for a face or a passcode.
    public static let vault = CoreDeadline(seconds: 5 * 60)
    /// A payment, from its first read to the network.
    public static let send = CoreDeadline(seconds: 4 * 60)
    /// A page's wallet request. While the app shows one of its prompts, it
    /// is the user who takes their time.
    public static let steps = CoreDeadline(seconds: 2 * 60, waitsForPrompts: true)
    /// A lookup, a chain read or a page's Swarm request, by the
    /// `deadline_ms` it is given.
    public static func session(_ milliseconds: Int) -> CoreDeadline {
        CoreDeadline(seconds: (milliseconds + 999) / 1000)
    }
    /// An upload, however long it takes: a minute after it last got on. It
    /// does with what the engine asks for it, and with each piece of its
    /// bytes. For a whole answer of the node's the engine waits 5 minutes
    /// (freedom-core design 0015, Deadlines and cancel).
    public static let progress = CoreDeadline(seconds: 60, isProgress: true)
    fileprivate static let wholeAnswer = CoreDeadline(seconds: 5 * 60)

    private let seconds: Int
    fileprivate let waitsForPrompts: Bool
    fileprivate let isProgress: Bool
    fileprivate var patience: Int { seconds + 15 }

    private init(seconds: Int, waitsForPrompts: Bool = false, isProgress: Bool = false) {
        self.seconds = seconds
        self.waitsForPrompts = waitsForPrompts
        self.isProgress = isProgress
    }
}

/// One run of freedom-core's engine, from its `core.hello` to its end. The
/// app takes the place of desktop's main process: it asks the engine
/// (`request`) and does what the engine can't (`handlers`): network,
/// light clients, prompts.
///
/// Nothing outlives a run: not the vault's unlock, not an endpoint's
/// reference. So whatever depends on one holds its session, and a new run is
/// a new `CoreSession`. Dropping the last reference ends the run.
public actor CoreSession {
    /// Does one of the engine's requests. Its task is cancelled when the
    /// engine no longer wants the answer. It throws a `CoreRefusal`; any
    /// other error counts as `network`.
    public typealias Handler = @Sendable (CoreRequest) async throws -> any Encodable & Sendable

    /// `{}`, as params or as a result.
    public struct Nothing: Codable, Sendable {
        public init() {}
    }

    private enum State {
        case running
        /// Asked to end. What was asked before may still be answered.
        case closing(since: Int)
        /// Cut off for the app's own reason. Nothing the engine says counts.
        case cutOff(CoreEnd, since: Int)
        case ended(CoreEnd)
    }

    private struct Pending {
        let reply: CheckedContinuation<CoreOutcome, Error>
        var expires: Int
        let deadline: CoreDeadline
        /// Whether a result has a body behind it.
        let hasBody: Bool
        /// The request it belongs to: itself, or the one that the engine
        /// asked something for, which this is about.
        let upload: UInt64
        /// What the engine asked, if this is a body for that.
        let asked: UInt64?
    }

    /// A body the app is sending.
    private struct Sending {
        let task: Task<Void, Never>?
        let upload: UInt64?
        /// Bytes sent that the engine hasn't let go of.
        var outstanding = 0
        /// Waits for it to let go of some.
        var waiting: CheckedContinuation<Void, Never>?
    }

    /// A body the engine is sending.
    private struct Receiving {
        /// Arrived, and not read.
        var held = Data()
        /// Nil until it is over.
        var end: Result<Void, CoreStreamError>?
        var reader: CheckedContinuation<Data?, Error>?
        let upload: UInt64
        let asked: UInt64?
        var expires: Int
    }

    /// One of the engine's requests that the app is at.
    struct Served {
        let task: Task<Void, Never>
        let isPrompt: Bool
        /// The app's request it is for.
        let upload: UInt64?
        /// Until when that request waits for this, once the node has all it
        /// needs for an answer.
        var isWaitedForUntil = 0
    }

    /// Requests waiting for an answer, as on desktop.
    static let maxPending = 256
    /// Bytes waiting to be sent. Small answers, cancels and credits go out
    /// whatever waits.
    static let maxHeld = 64 << 20
    static let small = 64 << 10

    private let link: any CoreLink
    private let handlers: [String: Handler]
    /// Finished when the run has ended.
    private let events: AsyncStream<CoreEvent>.Continuation?
    private let tick: Duration
    /// Takes in what the engine sends, until the end.
    private(set) var reader: Task<Void, Never>?

    /// What the engine said to `hasOldApp`, once it runs.
    public private(set) var oldApp = CoreOldApp.open

    /// For a node in this process that starts with a key the engine keeps.
    package nonisolated var engine: UInt64 { link.number }

    private var state = State.running
    private var endWaiters: [CheckedContinuation<CoreEnd, Never>] = []

    private var lastID: UInt64 = 0
    private var pending: [UInt64: Pending] = [:]
    private var arriving: CoreReassembly?
    /// Whether the engine may begin a large answer.
    private var engineHoldsCredit = true

    private var lastServedID: UInt64 = 0
    private(set) var serving: [UInt64: Served] = [:]

    /// By the engine's requests.
    private var sending: [UInt64: Sending] = [:]
    /// By the app's.
    private var receiving: [UInt64: Receiving] = [:]
    /// Bodies nobody reads any more, until the engine has heard.
    private var retired: Set<UInt64> = []

    private(set) var outbox = CoreOutbox()
    private var isWriting = false
    /// Sending may wait for the engine, so it has a thread of its own.
    private let writer = DispatchQueue(label: "com.browser.Freedom.core.writer", qos: .userInitiated)

    private(set) var ticks = 0
    private var ticker: Task<Void, Never>?

    /// Starts an engine on `profile` and says hello. Throws a
    /// `CoreStartError` when none could be started, or the `CoreEnd` of one
    /// that ended before it was ready. `events` gets what the engine says by
    /// itself, and is finished when the run has ended.
    public static func open(
        _ profile: CoreProfile,
        appVersion: String,
        handlers: [String: Handler],
        events: AsyncStream<CoreEvent>.Continuation? = nil
    ) async throws -> CoreSession {
        try await open(profile, appVersion: appVersion, handlers: handlers, events: events) { events in
            try CoreEngine.open(profile, log: { log.info("\($0, privacy: .public)") }, events: events)
        }
    }

    static func open(
        _ profile: CoreProfile,
        appVersion: String,
        handlers: [String: Handler],
        events told: AsyncStream<CoreEvent>.Continuation? = nil,
        tick: Duration = .seconds(1),
        link: (@escaping @Sendable (CoreLinkEvent) -> Void) throws -> any CoreLink
    ) async throws -> CoreSession {
        // The protocol bounds what can wait in it: one answer for each
        // request, one of them in fragments, and the engine's own requests,
        // 256 at most.
        let (events, feed) = AsyncStream.makeStream(of: CoreLinkEvent.self)
        let session = CoreSession(link: try link { feed.yield($0) }, handlers: handlers, events: told, tick: tick)
        await session.read(events)
        do {
            let hello: Hello = try await session.request(
                "core.hello", HelloParams(appVersion: appVersion, profile: profile), as: .shell, deadline: .start
            )
            guard hello.isUsable else { throw CoreEnd.protocolError }
            await session.begin(hello)
            log.info("freedom-core \(hello.core_version, privacy: .public)")
            return session
        } catch {
            let end = await session.close()
            guard end == .closed else { throw end }
            if error is CancellationError || error is CoreEnd { throw error }
            log.fault("freedom-core refused the hello: \(String(describing: error), privacy: .public)")
            throw CoreEnd.protocolError
        }
    }

    private init(
        link: any CoreLink, handlers: [String: Handler], events: AsyncStream<CoreEvent>.Continuation?, tick: Duration
    ) {
        self.link = link
        self.handlers = handlers
        self.events = events
        self.tick = tick
    }

    private func begin(_ hello: Hello) { oldApp = hello.old_app }

    deinit {
        reader?.cancel()
        serving.values.forEach { $0.task.cancel() }
        sending.values.forEach { $0.task?.cancel() }
        events?.finish()
        link.close()
    }

    private func read(_ events: AsyncStream<CoreLinkEvent>) {
        reader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.take(event)
            }
        }
    }

    // MARK: - Asking the engine

    /// Asks the engine and waits for its answer: the result, a `CoreError`,
    /// or the `CoreEnd` of a run that ended first. Cancelling the task
    /// cancels the request, unless the engine has already done it.
    ///
    /// `begun` gets the request's number before the engine gets the request:
    /// what the engine asks for it says that number.
    public nonisolated func request<Result: Decodable & Sendable>(
        _ method: String,
        _ params: some Encodable & Sendable = Nothing(),
        as caller: CoreCaller = .chrome,
        deadline: CoreDeadline,
        begun: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> Result {
        try await ask(method, params, caller, deadline, begun) { try $0.value() }
    }

    /// The same, for an answer with a body behind it, which the app needs to
    /// do the engine's request `asked`.
    public nonisolated func body<Head: Decodable & Sendable>(
        _ method: String,
        _ params: some Encodable & Sendable,
        for asked: UInt64,
        as caller: CoreCaller = .shell
    ) async throws -> (head: Head, body: CoreBody) {
        let (id, outcome) = try await exchange(method, params, caller, .progress, bodyFor: asked)
        if case .error(let error) = outcome { throw error }
        let body = CoreBody(self, id)
        return (try outcome.value(), body)
    }

    /// The same, for an answer with JSON in it that is handed on as the
    /// engine wrote it.
    public nonisolated func members(
        _ method: String,
        _ params: some Encodable & Sendable = Nothing(),
        as caller: CoreCaller = .chrome,
        deadline: CoreDeadline,
        begun: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> CoreMembers {
        try await ask(method, params, caller, deadline, begun) { try $0.members() }
    }

    private nonisolated func ask<Result>(
        _ method: String, _ params: some Encodable & Sendable, _ caller: CoreCaller, _ deadline: CoreDeadline,
        _ begun: (@Sendable (UInt64) -> Void)? = nil,
        _ read: (CoreOutcome) throws -> Result
    ) async throws -> Result {
        let (_, outcome) = try await exchange(method, params, caller, deadline, begun: begun)
        do {
            return try read(outcome)
        } catch let error as CoreError where error.code == "cancelled" && Task.isCancelled {
            throw CancellationError()
        }
    }

    private func exchange(
        _ method: String, _ params: some Encodable & Sendable, _ caller: CoreCaller, _ deadline: CoreDeadline,
        bodyFor asked: UInt64? = nil, begun: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> (id: UInt64, outcome: CoreOutcome) {
        switch state {
        case .running: break
        case .closing: throw CoreEnd.closed
        case .cutOff(let end, _), .ended(let end): throw end
        }
        let message = try CoreMessage.request(lastID + 1, method, params, caller)
        guard message.count <= CoreFrame.maxPayload else {
            throw CoreError(code: "too_large", message: "The request is too large")
        }
        guard pending.count < Self.maxPending, outbox.bytes + message.count <= Self.maxHeld else {
            throw CoreError(code: "busy", message: "Too many requests at once")
        }
        try Task.checkCancellation()
        lastID += 1
        let id = lastID
        begun?(id)
        let outcome = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                pending[id] = Pending(
                    reply: reply, expires: ticks + deadline.patience, deadline: deadline, hasBody: asked != nil,
                    upload: asked.flatMap { serving[$0]?.upload } ?? id, asked: asked
                )
                outbox.append(CoreFrame.message, message, request: id)
                write()
                watch()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        return (id, outcome)
    }

    /// A request that has left still waits for its answer: the engine may
    /// have been done with it, and always says so.
    private func cancel(_ id: UInt64) {
        guard let request = pending[id] else { return }
        if outbox.withdraw(request: id) {
            pending[id] = nil
            request.reply.resume(throwing: CancellationError())
        } else {
            post(CoreFrame.message, CoreMessage.cancel(id))
            gotOn(request.upload)
        }
    }

    /// An upload got on, and with it all that belongs to it.
    private func gotOn(_ upload: UInt64?) {
        guard let upload else { return }
        let expires = ticks + CoreDeadline.progress.patience
        for (id, request) in pending where request.upload == upload && request.deadline.isProgress {
            pending[id]!.expires = max(request.expires, expires)
        }
        for (id, body) in receiving where body.upload == upload { receiving[id]!.expires = max(body.expires, expires) }
    }

    /// The node has all it needs for an answer to what the engine asked.
    private func awaitsAnswer(to asked: UInt64) {
        serving[asked]?.isWaitedForUntil = ticks + CoreDeadline.wholeAnswer.patience
    }

    private func isOverdue(_ id: UInt64, _ request: Pending) -> Bool {
        guard request.expires <= ticks else { return false }
        return !request.deadline.isProgress || !serving.values.contains { $0.upload == id && $0.isWaitedForUntil > ticks }
    }

    // MARK: - Writing

    private func post(_ kind: UInt8, _ payload: Data) {
        outbox.append(kind, payload)
        write()
    }

    /// One frame at a time, so what matters more can still overtake the
    /// next.
    private func write() {
        guard !isWriting, let frame = outbox.next() else { return }
        isWriting = true
        // It may use the credit before the write is seen to be done.
        if frame.kind == CoreFrame.credit { engineHoldsCredit = true }
        writer.async { [link, weak self] in
            link.send(kind: frame.kind, frame.payload)
            Task { [weak self] in await self?.wrote() }
        }
    }

    private func wrote() {
        isWriting = false
        outbox.sent()
        write()
    }

    // MARK: - What the engine sends

    private func take(_ event: CoreLinkEvent) {
        switch event {
        case .ended(let end):
            // A failure of the engine's own says more than that it was
            // asked to end.
            if case .cutOff(let reason, _) = state, end == .closed { finish(reason) } else { finish(end) }
        case .frame(let kind, let payload):
            switch state {
            case .running, .closing: break
            case .cutOff, .ended: return
            }
            do {
                try take(kind, payload)
            } catch {
                log.fault("freedom-core broke the protocol, frame kind \(kind)")
                cutOff(.protocolError)
            }
        }
    }

    private func take(_ kind: UInt8, _ payload: Data) throws {
        guard payload.count <= CoreFrame.maxPayload else { throw CoreMalformed() }
        switch kind {
        case CoreFrame.message:
            try take(message: payload)
        case CoreFrame.begin:
            let begin = try CoreFrame.Begin(payload)
            guard engineHoldsCredit, pending[begin.id] != nil else { throw CoreMalformed() }
            engineHoldsCredit = false
            arriving = try CoreReassembly(begin)
        case CoreFrame.fragment, CoreFrame.last:
            guard var response = arriving else { throw CoreMalformed() }
            // Not held twice while it grows.
            arriving = nil
            guard let whole = try response.take(payload, isLast: kind == CoreFrame.last) else {
                arriving = response
                return
            }
            guard case .response(response.id, let outcome) = try CoreMessage(whole) else { throw CoreMalformed() }
            try answer(response.id, outcome)
            post(CoreFrame.credit, Data())
        case CoreFrame.credit:
            guard payload.isEmpty else { throw CoreMalformed() }
            // Asked to end, the app has dropped its replies.
            guard case .running = state else { return }
            try outbox.returnCredit()
            write()
        case CoreFrame.data, CoreFrame.end, CoreFrame.abort:
            try take(pieceOfBody: kind, payload)
        case CoreFrame.streamCredit:
            try take(streamCredit: payload)
        default:
            throw CoreMalformed()
        }
    }

    private func take(message: Data) throws {
        switch try CoreMessage(message) {
        case .response(let id, let outcome):
            guard id != arriving?.id else { throw CoreMalformed() }
            try answer(id, outcome)
        case .request(let request):
            guard request.id > lastServedID else { throw CoreMalformed() }
            lastServedID = request.id
            serve(request)
        case .cancel(let id):
            if let served = serving[id] {
                served.task.cancel()
                gotOn(served.upload)
            } else if sending[id] != nil {
                abort(id, .cancelled)
            } else if outbox.withdraw(piecesOf: id) {
                // All of it was sent, but its end hasn't left.
                post(abort: id, .cancelled)
            } else if outbox.withdraw(reply: id) {
                post(CoreFrame.message, CoreMessage.refusal(id, .cancelled))
            }
        case .event(let event):
            events?.yield(event)
        }
    }

    private func answer(_ id: UInt64, _ outcome: CoreOutcome) throws {
        guard let request = pending.removeValue(forKey: id) else { throw CoreMalformed() }
        if request.hasBody, case .result = outcome {
            receiving[id] = Receiving(upload: request.upload, asked: request.asked, expires: request.expires)
            gotOn(request.upload)
        }
        request.reply.resume(returning: outcome)
    }

    // MARK: - Bodies the engine sends

    private func take(pieceOfBody kind: UInt8, _ payload: Data) throws {
        let (id, rest) = try CoreFrame.read(stream: payload)
        guard receiving[id] != nil, receiving[id]?.end == nil else {
            guard retired.contains(id) else { throw CoreMalformed() }
            if kind != CoreFrame.data { retired.remove(id) }
            return
        }
        gotOn(receiving[id]!.upload)
        if kind != CoreFrame.data, let asked = receiving[id]!.asked { awaitsAnswer(to: asked) }
        switch kind {
        case CoreFrame.data:
            guard (1...CoreFrame.maxData).contains(rest.count),
                  receiving[id]!.held.count + rest.count <= CoreFrame.window else { throw CoreMalformed() }
            receiving[id]!.held.append(rest)
        case CoreFrame.end:
            guard rest.isEmpty else { throw CoreMalformed() }
            receiving[id]!.end = .success(())
        default:
            receiving[id]!.end = .failure(try CoreStreamError(json: rest))
        }
        if let reader = receiving[id]!.reader {
            receiving[id]!.reader = nil
            reader.resume(with: Result { try read(body: id)! })
        }
    }

    /// What there is to read: a piece, nil at the end, or nothing yet.
    private func read(body id: UInt64) throws -> Data?? {
        guard let body = receiving[id] else { throw CoreStreamError.cancelled }
        switch body.end {
        // What was sent before it broke off is of no use.
        case .failure(let error):
            receiving[id] = nil
            throw error
        case _ where !body.held.isEmpty:
            receiving[id]!.held = Data()
            if body.end == nil {
                post(CoreFrame.streamCredit, CoreFrame.stream(id, UInt32(body.held.count).bytes))
                gotOn(body.upload)
            }
            return body.held
        case .success:
            receiving[id] = nil
            return .some(nil)
        case nil: return nil
        }
    }

    func next(ofBody id: UInt64) async throws -> Data? {
        if case .ended(let end) = state { throw end }
        if case .cutOff(let end, _) = state { throw end }
        if let piece = try read(body: id) { return piece }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reader in
                receiving[id]!.reader = reader
            }
        } onCancel: {
            Task { await self.retire(body: id) }
        }
    }

    /// Nobody reads it any more.
    func retire(body id: UInt64) {
        guard let body = receiving.removeValue(forKey: id) else { return }
        body.reader?.resume(throwing: CancellationError())
        guard body.end == nil else { return }
        retired.insert(id)
        post(CoreFrame.message, CoreMessage.cancel(id))
    }

    // MARK: - Doing what the engine asks

    private func serve(_ request: CoreRequest) {
        guard case .running = state else { return }
        let id = request.id
        let handler = handlers[request.method]
        let task = Task { [weak self] in
            var body: CoreStreamedReply?
            let reply = await Self.reply(to: request, handler, &body)
            guard await self?.served(id, reply, body) == true, let body else { return }
            await self?.send(body, id)
        }
        let upload = request.parent
        serving[id] = Served(task: task, isPrompt: request.method == "approval.request", upload: upload)
        gotOn(upload)
        if request.method == "shell.swarm_api" { awaitsAnswer(to: id) }
    }

    private nonisolated static func reply(
        to request: CoreRequest, _ handler: Handler?, _ body: inout CoreStreamedReply?
    ) async -> Data {
        let id = request.id
        guard let handler else {
            log.fault("nothing does \(request.method, privacy: .public)")
            return CoreMessage.refusal(id, .refused)
        }
        do {
            try Task.checkCancellation()
            let result = try await handler(request)
            let message = try CoreMessage.result(id, result)
            body = result as? CoreStreamedReply
            return message
        } catch let broken as CoreBrokenRule {
            return CoreMessage.refusal(id, broken)
        } catch let refusal as CoreRefusal {
            return CoreMessage.refusal(id, refusal)
        } catch {
            if Task.isCancelled { return CoreMessage.refusal(id, .cancelled) }
            log.error("\(request.method, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
            return CoreMessage.refusal(id, .network)
        }
    }

    /// Says whether `body` may follow.
    private func served(_ id: UInt64, _ reply: Data, _ body: CoreStreamedReply?) -> Bool {
        guard let served = serving.removeValue(forKey: id) else { return false }
        gotOn(served.upload)
        if body != nil {
            guard !served.task.isCancelled else {
                post(CoreFrame.message, CoreMessage.refusal(id, .cancelled))
                return false
            }
            sending[id] = Sending(task: served.task, upload: served.upload)
            post(CoreFrame.message, reply)
            return true
        }
        if reply.count > CoreFrame.maxPayload, served.task.isCancelled {
            // Nobody waits for it, and others may wait behind it.
            post(CoreFrame.message, CoreMessage.refusal(id, .cancelled))
        } else if reply.count > CoreFrame.maxMessage {
            post(CoreFrame.message, CoreMessage.refusal(id, .tooLarge))
        } else if reply.count >= Self.small, outbox.bytes + reply.count > Self.maxHeld {
            post(CoreFrame.message, CoreMessage.refusal(id, .busy))
        } else {
            outbox.append(reply: reply, to: id)
            write()
        }
        return false
    }

    // MARK: - Bodies the app sends

    /// Until its end, or until the engine or the run no longer wants it.
    private func send(_ body: CoreStreamedReply, _ id: UInt64) async {
        do {
            while let piece = try await body.next() {
                var rest = piece[...]
                while !rest.isEmpty {
                    if sending[id]?.outstanding == CoreFrame.window {
                        await withCheckedContinuation { sending[id]!.waiting = $0 }
                    }
                    guard let outstanding = sending[id]?.outstanding else { return }
                    let part = rest.prefix(min(CoreFrame.maxData, CoreFrame.window - outstanding))
                    rest = rest.dropFirst(part.count)
                    sending[id]!.outstanding += part.count
                    outbox.append(piece: CoreFrame.stream(id, part), of: id)
                    write()
                    gotOn(sending[id]!.upload)
                }
            }
            guard let body = sending.removeValue(forKey: id) else { return }
            outbox.append(CoreFrame.end, piece: CoreFrame.stream(id), of: id)
            write()
            gotOn(body.upload)
        } catch {
            abort(id, error as? CoreStreamError ?? .failed)
        }
    }

    private func abort(_ id: UInt64, _ error: CoreStreamError) {
        guard let body = sending.removeValue(forKey: id) else { return }
        body.task?.cancel()
        body.waiting?.resume()
        outbox.withdraw(piecesOf: id)
        post(abort: id, error)
        gotOn(body.upload)
    }

    private func post(abort id: UInt64, _ error: CoreStreamError) {
        guard let error = try? JSONEncoder().encode(error) else { return }
        post(CoreFrame.abort, CoreFrame.stream(id, error))
    }

    private func take(streamCredit payload: Data) throws {
        let (id, rest) = try CoreFrame.read(stream: payload)
        let credit = rest.reduce(0) { $0 << 8 | Int($1) }
        guard rest.count == 4, credit > 0, id <= lastServedID else { throw CoreMalformed() }
        // One that has ended meanwhile needs none.
        guard let body = sending[id] else { return }
        guard credit <= body.outstanding else { throw CoreMalformed() }
        sending[id]!.outstanding -= credit
        sending[id]!.waiting = nil
        body.waiting?.resume()
        gotOn(body.upload)
    }

    // MARK: - The end

    /// Ends the run and says how it ended. What the engine has taken in is
    /// still done and answered where it gets to it; a request the app hadn't
    /// written yet fails with the end.
    @discardableResult
    public func close() async -> CoreEnd {
        if case .running = state {
            state = .closing(since: ticks)
            stopServing()
            link.close()
            watch()
        }
        return await ended()
    }

    /// Waits for the end, whoever asks for it.
    public func ended() async -> CoreEnd {
        if case .ended(let end) = state { return end }
        return await withCheckedContinuation { endWaiters.append($0) }
    }

    /// How the run ended, or nil while it takes requests. One that is ending
    /// is waited for.
    public func endIfOver() async -> CoreEnd? {
        if case .running = state { return nil }
        return await ended()
    }

    /// Ends a run that can't go on, for `reason`.
    private func cutOff(_ reason: CoreEnd) {
        state = .cutOff(reason, since: ticks)
        stopServing()
        link.close()
        failPending(reason)
        watch()
    }

    private func finish(_ end: CoreEnd) {
        if case .ended = state { return }
        state = .ended(end)
        reader?.cancel()
        stopServing()
        events?.finish()
        failPending(end)
        endWaiters.forEach { $0.resume(returning: end) }
        endWaiters = []
        if end != .closed { log.error("freedom-core ended: \(String(describing: end), privacy: .public)") }
    }

    private func stopServing() {
        serving.values.forEach { $0.task.cancel() }
        serving = [:]
        let bodies = sending.values
        sending = [:]
        bodies.forEach {
            $0.task?.cancel()
            $0.waiting?.resume()
        }
        outbox = CoreOutbox()
    }

    private func failPending(_ end: CoreEnd) {
        let failed = pending.values
        pending = [:]
        arriving = nil
        failed.forEach { $0.reply.resume(throwing: end) }
        let readers = receiving.values.compactMap(\.reader)
        (receiving, retired) = ([:], [])
        readers.forEach { $0.resume(throwing: end) }
    }

    /// How long an engine asked to end may take: its start, the writes under
    /// way and the frames already made (design 0018, `close`), and more.
    private static let endSeconds = 30

    /// Counts the seconds the app is running while something is due. A tick
    /// that took far longer isn't counted: iOS had suspended the app, and
    /// the engine with it.
    private func watch() {
        guard ticker == nil else { return }
        ticker = Task {
            while isWaiting {
                let start = ContinuousClock.now
                try? await Task.sleep(for: tick)
                if ContinuousClock.now - start < tick * 5 { count() }
                if isOverdue {
                    log.fault("freedom-core hangs")
                    link.close()
                    finish(.hung)
                }
            }
            ticker = nil
        }
    }

    private func count() {
        ticks += 1
        guard serving.values.contains(where: \.isPrompt) else { return }
        for (id, request) in pending where request.deadline.waitsForPrompts { pending[id]?.expires += 1 }
    }

    private var isWaiting: Bool {
        switch state {
        case .running: !pending.isEmpty || receiving.values.contains { $0.end == nil }
        case .closing, .cutOff: true
        case .ended: false
        }
    }

    private var isOverdue: Bool {
        switch state {
        case .running:
            pending.contains { isOverdue($0.key, $0.value) }
                || receiving.values.contains { $0.end == nil && $0.expires <= ticks }
        case .closing(let since), .cutOff(_, let since): ticks - since >= Self.endSeconds
        case .ended: false
        }
    }
}

/// Whether the engine has what the app before it kept (freedom-core design
/// 0021, What has been taken).
public enum CoreOldApp: String, Decodable, Sendable {
    /// It hasn't, and does nothing that needs it.
    case open
    /// It has, and works with it from its next run on.
    case taken
    case done
}

// MARK: - core.hello

private struct HelloParams: Encodable {
    let `protocol` = 2
    let shell_version: String
    let auto_lock_ms = 15 * 60 * 1000
    let frames = ["fragment", "stream"]
    let grant_root: String
    /// The stores that are the engine's alone to write: what sites may do,
    /// the wallet's accounts, its payments, and what Swarm keeps for sites.
    /// None is loaded before the engine has all of the app before it.
    let grant_moved = ["dapp", "swarm", "radicle"]
    let store_moved = ["vault_meta", "intents", "payments", "swarm_stores"]
    let swarm_dir: String
    let old_app: Bool

    init(appVersion: String, profile: CoreProfile) {
        shell_version = appVersion
        grant_root = profile.freedomRoot.corePath
        swarm_dir = profile.swarmFolder.corePath
        old_app = profile.hasOldApp
    }
}

private struct Hello: Decodable {
    let `protocol`: Int
    let core_version: String
    let capabilities: [String]
    let old_app: CoreOldApp

    var isUsable: Bool { `protocol` == 2 && ["fragments", "streams"].allSatisfy(capabilities.contains) }
}

private extension UInt32 {
    var bytes: Data { withUnsafeBytes(of: bigEndian) { Data($0) } }
}
