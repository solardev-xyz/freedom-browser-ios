@testable import CoreKit
@testable import Freedom
import Foundation
import MyotisKit
import Synchronization

/// The servers, gateways and light client of one recorded scenario: each
/// request the engine makes gets the answer the recorded one got, as long
/// after it.
///
/// The engine picks its servers at random, so another one may be asked than
/// was recorded. Only their order tells the servers of a scenario apart: the
/// n-th that is asked about the name plays the n-th that was. (Asked for the
/// newest block, they all say the same.) That order, and which request is
/// which, is read off the engine's own frames, before the app sees them.
nonisolated final class RecordedWorld: Sendable {
    /// One request of the engine's.
    fileprivate struct Ask {
        var id: UInt64
        let kind: String
        let subject: Subject
        /// The recorded exchange that answers it.
        var exchange: Int?
        var due: ContinuousClock.Instant?
        /// The app is at it.
        var waiting: CheckedContinuation<Recording.Exchange?, Never>?
        var isTaken = false
        /// Answered, by the app or by nobody: the engine has cancelled it.
        var isOver = false
    }

    fileprivate enum Subject: Equatable {
        case server(host: String, path: String, body: String)
        case gateway(url: String, body: String?)
        case call(to: String, data: String)
    }

    fileprivate struct State {
        var exchanges: [Recording.Exchange] = []
        var used: Set<Int> = []
        var step = 0
        /// How much slower than recorded everything goes.
        var pace = 1.0
        /// Who plays whom, and who has been cast in this step. The engine
        /// picks its servers at random, so each step has its own cast. A
        /// server keeps its part if the step still has it: it may be known
        /// for having failed.
        var roles: [String: String] = [:]
        var parts: [String] = []
        var cast: Set<String> = []
        var configured: Set<String> = []
        var asks: [Ask] = []
        var misses: [String] = []
    }

    private let state = Mutex(State())

    // MARK: - The scenario

    func begin(_ scenario: Recording.Scenario, pace: Double) {
        let exchanges = Self.seen(scenario.io)
        state.withLock {
            // One it isn't done with would never end.
            for ask in $0.asks { ask.waiting?.resume(returning: nil) }
            $0 = State(
                exchanges: exchanges, pace: pace,
                configured: Set(exchanges.compactMap(\.host).filter(scenario.isConfigured))
            )
        }
    }

    func begin(step: Int) {
        state.withLock { state in
            state.step = step
            (state.cast, state.parts) = ([], [])
            for exchange in state.exchanges where exchange.step == step {
                guard exchange.kind == "tezos" || exchange.method == "eth_call", let host = exchange.host,
                      state.configured.contains(host), !state.parts.contains(host) else { continue }
                state.parts.append(host)
            }
        }
    }

    /// What was asked for that nobody had recorded.
    var misses: [String] { state.withLock(\.misses) }

    func role(of host: String) -> String { state.withLock { $0.roles[host] ?? host } }

    /// Answers what is due, one request after the other in the order the
    /// engine made them. Two answers that were recorded at one instant would
    /// overtake each other else, and which came first can matter.
    func answer() async {
        while !Task.isCancelled {
            guard let id = nextDue() else {
                try? await Task.sleep(for: .microseconds(300))
                continue
            }
            deliver(id)
            let giveUp = ContinuousClock.now + .milliseconds(300)
            while !Task.isCancelled, ContinuousClock.now < giveUp, isUnderWay(id) {
                try? await Task.sleep(for: .microseconds(100))
            }
        }
    }

    private func nextDue() -> UInt64? {
        state.withLock { state in
            let now = ContinuousClock.now
            let next = state.asks.filter { !$0.isOver && $0.due != nil }.min { ($0.due!, $0.id) < ($1.due!, $1.id) }
            guard let next, next.due! <= now, next.waiting != nil else { return nil }
            return next.id
        }
    }

    private func deliver(_ id: UInt64) {
        state.withLock { state in
            guard let at = state.asks.firstIndex(where: { $0.id == id }), let exchange = state.asks[at].exchange else { return }
            state.asks[at].waiting?.resume(returning: state.exchanges[exchange])
            state.asks[at].waiting = nil
            state.asks[at].due = nil
            // Sent on, or told to come back.
            if let next = state.exchanges.next(after: exchange, unless: state.used) {
                state.used.insert(next)
                state.asks[at].exchange = next
                state.asks[at].isTaken = false
            }
        }
    }

    private func isUnderWay(_ id: UInt64) -> Bool {
        state.withLock { state in
            state.asks.first { $0.id == id }.map { !$0.isOver && $0.isTaken } ?? false
        }
    }

    // MARK: - What the engine and the app say to each other

    /// A frame of the engine's, before the app gets it.
    func engineSays(_ event: CoreLinkEvent, _ endpoints: CoreEndpoints) {
        guard case .frame(CoreFrame.message, let payload) = event,
              let message = JSONValue(text: String(decoding: payload, as: UTF8.self)),
              let id = message["id"]?.number.map(UInt64.init)
        else { return }
        switch message["type"]?.string {
        case "request": asked(id, message["method"]?.string ?? "", message["params"] ?? .null, endpoints)
        case "cancel": over(id)
        default: break
        }
    }

    func appSays(_ kind: UInt8, _ payload: Data) {
        guard [CoreFrame.message, CoreFrame.begin].contains(kind),
              let message = JSONValue(text: String(decoding: payload, as: UTF8.self)),
              kind == CoreFrame.begin || message["type"]?.string == "response",
              let id = message["id"]?.number.map(UInt64.init)
        else { return }
        state.withLock { state in
            // Of two requests that are alike, the app was given the answer
            // to one for the other.
            guard let at = state.asks.firstIndex(where: { $0.id == id }), state.asks[at].waiting != nil,
                  let other = state.asks.firstIndex(where: {
                      $0.subject == state.asks[at].subject && $0.isTaken && !$0.isOver && $0.waiting == nil
                  }) else { return }
            (state.asks[at].id, state.asks[other].id) = (state.asks[other].id, id)
        }
        over(id)
    }

    private func over(_ id: UInt64) {
        state.withLock { state in
            guard let at = state.asks.firstIndex(where: { $0.id == id }) else { return }
            state.asks[at].isOver = true
            state.asks[at].waiting?.resume(returning: nil)
            state.asks[at].waiting = nil
        }
    }

    private func asked(_ id: UInt64, _ method: String, _ params: JSONValue, _ endpoints: CoreEndpoints) {
        let body = params["body"]?.string
        func server(_ purpose: CoreEndpoints.Server.Purpose) -> String {
            guard let server = params["endpoint"]?.string.flatMap(endpoints.server), server.purpose == purpose else { return "?" }
            return server.url.host() ?? "?"
        }
        state.withLock { state in
            let ask: Ask
            switch method {
            case "shell.rpc":
                let host = server(.names)
                let sent = body.flatMap(JSONValue.init(text:))
                let role = sent?["method"] == .string("eth_call") ? state.role(for: host) : nil
                ask = Ask(id: id, kind: "rpc", subject: .server(host: host, path: "", body: body ?? ""), exchange: state.take {
                    $0.kind == "rpc" && $0.method == sent?["method"]?.string && $0.params == sent?["params"]
                } preferring: { role == nil || $0.host == role })
            case "shell.tezos":
                let (host, path) = (server(.tezos), params["path"]?.string ?? "")
                ask = Ask(id: id, kind: "tezos", subject: .server(host: host, path: path, body: body ?? ""), exchange: state.take {
                    $0.kind == "tezos" && $0.path == path && $0.method == params["method"]?.string && $0.body == body
                } preferring: { [role = state.role(for: host)] in $0.host == role })
            case "shell.gateway":
                let url = params["url"]?.string ?? ""
                ask = Ask(id: id, kind: "gateway", subject: .gateway(url: url, body: body), exchange: state.take {
                    $0.kind == "gateway" && $0.url == url && $0.method == params["method"]?.string && $0.body == body
                })
            case "shell.verified":
                let (to, data) = (params["to"]?.string ?? "", params["data"]?.string ?? "")
                ask = Ask(id: id, kind: "verified", subject: .call(to: to, data: data), exchange: state.take {
                    let call = $0.kind == "verified" ? $0.params?.array?.first : $0.kind == "verified-op" ? $0.params : nil
                    return call?["to"]?.string?.lowercased() == to && call?["data"]?.string?.lowercased() == data
                })
            default:
                return
            }
            state.asks.append(ask)
            state.schedule(state.asks.count - 1)
            if ask.exchange == nil { state.misses.append("\(ask.kind) \(ask.subject)") }
        }
    }

    // MARK: - The app's side

    /// The recorded exchange, when it is due. Nil when there is none, or
    /// nobody waits for it any more.
    private func exchange(_ subject: Subject) async -> Recording.Exchange? {
        await withCheckedContinuation { reply in
            state.withLock { state in
                guard let at = state.asks.firstIndex(where: {
                    !$0.isTaken && !$0.isOver && $0.subject.isAnswered(by: subject)
                }), state.asks[at].exchange != nil else { return reply.resume(returning: nil) }
                state.asks[at].isTaken = true
                state.asks[at].waiting = reply
                if state.asks[at].due == nil { state.schedule(at) }
            }
        }
    }

    func http(_ request: URLRequest, _ body: Data) async -> StubHTTP.Answer? {
        let url = request.url!
        let path = url.path(percentEncoded: true) + (url.query(percentEncoded: true).map { "?\($0)" } ?? "")
        let found = await exchange(.server(host: url.host()!, path: path, body: String(decoding: body, as: UTF8.self)))
        return found?.answer.map { answer in
            StubHTTP.Answer(
                Int(answer["status"]?.number ?? 0), answer["body"]?.string ?? "",
                headers: answer["location"]?.string.map { ["Location": $0] } ?? [:]
            )
        }
    }

    func gateway(_ url: String, _ body: Data?) async throws -> (status: Int, body: Data) {
        let found = await exchange(.gateway(url: url, body: body.map { String(decoding: $0, as: UTF8.self) }))
        guard let answer = found?.answer, answer["redirect"] == nil else { throw CoreRefusal.refused }
        return (Int(answer["status"]?.number ?? 0), Data((answer["body"]?.string ?? "").utf8))
    }

    func prove(_ to: String, _ data: String) async -> MyotisCallOutcome {
        guard let answer = await exchange(.call(to: to, data: data))?.answer else { return .error("?") }
        let result = answer["data"]?.string ?? answer["result"]?["resultHex"]?.string
        let block = answer["result"]?["optimisticBlockNumber"]?.number.map(UInt64.init)
        if let result { return .ok(resultHex: result, block: block) }
        if let revert = answer["revert"]?.string { return .revert(dataHex: revert) }
        return answer["failure"] == .string("unavailable") ? .unavailable(reason: "") : .error("")
    }

    // MARK: - Reading a recording

    /// What the app is asked for in a recorded run. The recorded browser ran
    /// a lookup through its light client as one operation, and the recording
    /// has what happened inside it too: the engine makes those calls itself.
    /// A call of its own is recorded twice, and only the inner one has the
    /// revert it was answered with, or what the browser threw away because
    /// its light client had changed.
    private static func seen(_ io: [Recording.Exchange]) -> [Recording.Exchange] {
        let records = Set(io.filter { $0.op == "record" }.map(\.id))
        return io.compactMap { exchange in
            if let within = exchange.within { return records.contains(within) ? exchange : nil }
            guard exchange.kind == "verified-op" else { return exchange }
            guard exchange.op == "call" else { return nil }
            let inner = io.first { $0.within == exchange.id }
            let isInner = inner?.answer?["revert"] != nil || exchange.answer?["failure"] == .string("lifecycle")
            return isInner ? inner : exchange
        }
    }
}

nonisolated private extension RecordedWorld.State {
    /// The first recorded exchange that fits and wasn't used yet. Servers
    /// that behave alike can stand in for each other.
    mutating func take(
        _ fits: (Recording.Exchange) -> Bool, preferring preferred: (Recording.Exchange) -> Bool = { _ in true }
    ) -> Int? {
        let all = exchanges.indices.filter { exchanges[$0].step == step && fits(exchanges[$0]) }
        let unused = all.filter { !used.contains($0) }
        let found = unused.first { preferred(exchanges[$0]) } ?? unused.first
        if let found { used.insert(found) }
        return found
    }

    mutating func role(for host: String) -> String {
        if cast.contains(host), let role = roles[host] { return role }
        let spoken = Set(roles.filter { $0.key != host && !cast.contains($0.key) }.values)
        let role = parts.first { $0 == roles[host] } ?? parts.first { !spoken.contains($0) } ?? parts.first ?? roles[host] ?? host
        parts.removeAll { $0 == role }
        cast.insert(host)
        roles[host] = role
        return role
    }

    /// Nothing is due for an exchange that was never answered.
    mutating func schedule(_ at: Int) {
        guard let exchange = asks[at].exchange.map({ exchanges[$0] }), let end = exchange.end, exchange.answer != nil else { return }
        // The recorded browser waited 10 ms before it asked a server.
        let pause = exchange.kind == "rpc" ? 10.0 : 0
        asks[at].due = .now + .milliseconds((end - exchange.t + pause) * pace)
    }
}

nonisolated private extension RecordedWorld.Subject {
    /// Whether the app is at this request. The server's own address may have
    /// a path too.
    func isAnswered(by other: Self) -> Bool {
        if case .server(let host, let path, let body) = self, case .server(let asked, let whole, let sent) = other {
            return host == asked && body == sent && whole.hasSuffix(path)
        }
        return self == other
    }
}

nonisolated private extension [Recording.Exchange] {
    /// Where an answer that sends the request on, or back, led to.
    func next(after index: Int, unless used: Set<Int>) -> Int? {
        let exchange = self[index]
        guard exchange.kind == "rpc", let status = exchange.answer?["status"]?.number, let end = exchange.end,
              [301, 302, 307, 308, 429].contains(status) else { return nil }
        return indices.first { !used.contains($0) && self[$0].chain == exchange.chain && self[$0].t >= end }
    }
}

nonisolated private extension Recording.Scenario {
    func isConfigured(_ host: String) -> Bool {
        ([world] + steps.compactMap(\.world)).contains { world in
            world["endpoints"]?.array?.contains { $0.string.flatMap(URL.init(string:))?.host() == host } == true
        }
    }
}

// MARK: - In place of the light client and the engine's link

@MainActor
final class RecordedLightClient: LightClient {
    var isReady = false
    private let world: RecordedWorld

    init(_ world: RecordedWorld) { self.world = world }

    func isReady(chainId _: UInt64) -> Bool { isReady }
    func prove(chainId _: UInt64, to: String, data: String) async -> MyotisCallOutcome { await world.prove(to, data) }
    func read(chainId _: UInt64, _: MyotisRead) async -> String? { nil }
    func sendRawTransaction(chainId _: UInt64, rawHex _: String) async -> MyotisBroadcastOutcome { .notRunning }
}

/// The real engine's link, with the world listening.
nonisolated struct OverheardLink: CoreLink {
    let engine: CoreEngine
    let world: RecordedWorld
    var number: UInt64 { engine.number }

    func send(kind: UInt8, _ payload: Data) {
        engine.send(kind: kind, payload)
        world.appSays(kind, payload)
    }

    func close() { engine.close() }
}
