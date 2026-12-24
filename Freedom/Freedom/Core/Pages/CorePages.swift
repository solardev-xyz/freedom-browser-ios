import CoreKit
import Foundation

/// A page as the engine is told of it.
nonisolated struct PageDocument: Equatable, Sendable {
    /// Counts up over all tabs, so no two documents ever have the same one.
    /// Of a paired computer it is the session's.
    let navigation: Int
    /// Nil for a page that can't be told from others, and so has no
    /// permissions.
    let site: SiteIdentity?
    /// The network of an app that lives in a contract. It has no other.
    var chainID: Int?

    /// What its permissions are under.
    var key: String { site?.key ?? "" }

    var context: CorePage {
        CorePage(origin: key, top_origin: key, frame: 0, navigation: navigation, agent: false)
    }
}

/// A tab, or the session with a paired computer: who shows a document, and
/// the questions about what it asks for.
@MainActor
protocol PageHost: AnyObject {
    /// The one it shows now.
    var document: PageDocument? { get }
    /// At most one at a time.
    var prompt: CorePrompt? { get set }
    func hear(_ event: PageEvent)
}

/// What a page's `window.ethereum` tells it by itself.
nonisolated enum PageEvent: Equatable, Sendable {
    case accountsChanged([String])
    case connect(chainID: Int)
    case chainChanged(Int)
}

/// The engine's answer to a page: a result, or an error in EIP-1193's form.
nonisolated enum PageAnswer: Equatable, Sendable {
    case result(JSONValue)
    case error(code: Int, message: String, data: JSONValue?)

    static func failed(_ message: String) -> PageAnswer { .error(code: -32603, message: message, data: nil) }
}

/// Between the pages and the engine (freedom-core's designs 0011 and 0012).
/// The engine serves `window.ethereum` and decides; this passes on, shows
/// its questions, and knows which page is still there.
@MainActor
final class CorePages {
    /// What the engine reads of the app's settings.
    struct Settings {
        var networks: @MainActor () -> [Network]
        var selected: @MainActor () -> Int
        /// A site has switched to another network, which is every tab's.
        var select: @MainActor (Int) -> Void
        /// Has the engine know how the networks are set up.
        var settle: @MainActor () async throws -> Void
    }

    struct Network {
        let id: Int
        let name: String
        let symbol: String
        /// Whether there is anyone to ask about it.
        let isAvailable: Bool
    }

    private struct Host { weak var it: (any PageHost)? }

    private struct Number: Hashable {
        let key: String
        let navigation: Int
    }

    private weak var runtime: CoreRuntime?
    private let settings: Settings
    /// By the document they last asked for.
    private var hosts: [Number: Host] = [:]

    init(settings: Settings) { self.settings = settings }

    func use(_ runtime: CoreRuntime) { self.runtime = runtime }

    // MARK: - A page's request

    func request(_ method: String, _ params: JSONValue?, from host: any PageHost) async -> PageAnswer {
        await ask(method, params, from: host) { run, document, asked in
            try await run.session.request(
                "eip1193.request", asked, as: .page(document.context), deadline: .steps
            )
        }
    }

    /// The same for the computer that is paired with this phone. Its session
    /// stands for a page, and the engine makes that page itself.
    func request(_ method: String, _ params: JSONValue?, ofPaired host: any PageHost) async -> PageAnswer {
        await ask(method, params, from: host) { run, document, asked in
            try await run.session.request(
                "remote.request", OfSession(session: document.navigation, request: asked), as: .chrome,
                deadline: .steps
            )
        }
    }

    private func ask(
        _ method: String, _ params: JSONValue?, from host: any PageHost,
        _ send: (CoreRuntime.Run, PageDocument, Asked) async throws -> Answered
    ) async -> PageAnswer {
        guard let runtime, let document = host.document else { return .failed("The wallet isn't available") }
        hosts = hosts.filter { $0.value.it != nil }
        hosts[Number(key: document.key, navigation: document.navigation)] = Host(it: host)
        do {
            try await settings.settle()
            let run = try await runtime.run()
            let asked = Asked(method: method, params: params, world: world(for: document))
            return try await send(run, document, asked).answer(without: run.endpoints)
        } catch let error as CoreError where error.code == "old_app_pending" {
            return .failed("Open your wallet in the app once, then try again")
        } catch {
            return .failed("The wallet isn't available")
        }
    }

    private func world(for document: PageDocument) -> World {
        World(
            chain: document.chainID, window_chain: settings.selected(),
            networks: Dictionary(settings.networks().map { ("\($0.id)", $0) }) { first, _ in first }
                .mapValues { World.Network(name: $0.name, available: $0.isAvailable, symbol: $0.symbol) }
        )
    }

    // MARK: - The engine's questions

    var handlers: [String: CoreSession.Handler] {
        [
            "approval.request": { [weak self] request in
                let ask: Ask = try request.params()
                let kind = try ask.kind(from: request)
                guard let self else { throw CoreRefusal.refused }
                return await self.show(ask, kind)
            },
            "approval.recheck": { [weak self] request in
                let ask: Recheck = try request.params()
                return Rechecked(live: await self?.host(of: ask.page) != nil, agent: false)
            },
            "eip1193.select_chain": { [weak self] request in
                let ask: Selection = try request.params()
                guard let self else { throw CoreRefusal.refused }
                await self.select(ask.chain_id)
                return CoreSession.Nothing()
            },
        ]
    }

    /// Whoever shows the page of a request, if it still does.
    private func host(of page: CorePage) -> (any PageHost)? {
        guard let host = hosts[Number(key: page.origin, navigation: page.navigation)]?.it,
              host.document?.context.isSame(as: page) == true else { return nil }
        return host
    }

    private func select(_ chain: Int) { settings.select(chain) }

    private func show(_ ask: Ask, _ kind: CorePrompt.Kind) async -> Told {
        guard let host = host(of: ask.page), let document = host.document, let site = document.site else {
            return Told(prompt: ask.prompt, closed: CorePrompt.Decision.Reason.navigated.rawValue)
        }
        guard host.prompt == nil else { return Told(prompt: ask.prompt, busy: true) }
        let prompt = CorePrompt(id: ask.prompt, site: site, kind: kind)
        host.prompt = prompt
        let decision = await withTaskCancellationHandler {
            await prompt.decision()
        } onCancel: {
            Task { @MainActor in prompt.decide(.closed(.cancelled)) }
        }
        if host.prompt === prompt { host.prompt = nil }
        // Decided about a page that has gone meanwhile.
        guard host.document == document else {
            return Told(prompt: ask.prompt, closed: CorePrompt.Decision.Reason.navigated.rawValue)
        }
        switch decision {
        case .approved(let choices):
            return Told(
                prompt: ask.prompt, handle: Self.handle(), approve: true, choices: choices, world: world(for: document)
            )
        case .rejected: return Told(prompt: ask.prompt, handle: Self.handle(), approve: false, choices: [:])
        case .closed(let reason): return Told(prompt: ask.prompt, closed: reason.rawValue)
        }
    }

    /// One user's one decision. The engine takes each once.
    private static func handle() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    // MARK: - Telling the pages

    /// A site was connected to an account, or to another, or to none any
    /// more. All of its pages hear it that have asked for anything yet.
    func accountsChanged(to accounts: [String], of key: String, isNew: Bool) {
        for host in hosts.values.compactMap(\.it) {
            guard let document = host.document, document.key == key else { continue }
            host.hear(.accountsChanged(accounts))
            if isNew { host.hear(.connect(chainID: document.chainID ?? settings.selected())) }
        }
    }

    /// The user or a site has picked another network. An app that lives in a
    /// contract keeps its own.
    func networkChanged(to chain: Int) {
        for host in hosts.values.compactMap(\.it) where host.document?.chainID == nil { host.hear(.chainChanged(chain)) }
    }
}

// MARK: - Messages

nonisolated extension CorePage {
    /// The engine sends it back as it got it.
    func isSame(as other: CorePage) -> Bool {
        navigation == other.navigation && origin == other.origin && top_origin == other.top_origin && frame == other.frame
    }
}

nonisolated private struct World: Encodable, Sendable {
    struct Network: Encodable, Sendable {
        let name: String
        let available: Bool
        let symbol: String
    }

    let enabled = true
    let chain: Int?
    let window_chain: Int
    /// The engine has them, and puts them in.
    let wallets: [Int] = []
    let networks: [String: Network]
}

nonisolated private struct Asked: Encodable, Sendable {
    let method: String
    let params: JSONValue?
    let world: World
}

nonisolated private struct OfSession: Encodable, Sendable {
    let session: Int
    let request: Asked
}

nonisolated private struct Answered: Decodable, Sendable {
    struct Failure: Decodable, Sendable { let code: Int; let message: String; let data: JSONValue? }

    /// `null` is an answer too.
    let result: JSONValue?
    let error: Failure?

    func answer(without endpoints: CoreEndpoints) -> PageAnswer {
        guard let error else { return .result(result ?? .null) }
        // It may quote a server, which may quote the address it was asked at
        // and the key in it. Neither is a page's to know.
        return .error(
            code: error.code, message: endpoints.withoutSecrets(error.message),
            data: error.data?.mapStrings(endpoints.withoutSecrets)
        )
    }
}

nonisolated private struct Ask: Decodable, Sendable {
    let prompt: String
    let page: CorePage
    let kind: String

    private struct Seen<View: Decodable>: Decodable { let view: View }
    private struct Choices: Decodable {
        struct Offered: Decodable { let alwaysAllow: [Bool]? }
        let choices: Offered
    }

    func kind(from request: CoreRequest) throws -> CorePrompt.Kind {
        switch kind {
        case "eth.connect":
            let seen: Seen<ConnectView> = try request.params()
            return .connect(seen.view)
        case "eth.sign":
            var view = (try request.params() as Seen<SignView>).view
            view.offersAlways = (try request.params() as Choices).choices.alwaysAllow?.contains(true) == true
            return .sign(view)
        case "eth.send":
            let seen: Seen<SendView> = try request.params()
            return .send(seen.view)
        case "vault.unlock": return .unlock
        default: throw CoreRefusal.refused
        }
    }
}

nonisolated private struct Recheck: Decodable, Sendable { let page: CorePage }
nonisolated private struct Rechecked: Encodable, Sendable { let live, agent: Bool }
nonisolated private struct Selection: Decodable, Sendable { let chain_id: Int }

nonisolated private struct Told: Encodable, Sendable {
    let prompt: String
    var handle: String?
    var approve: Bool?
    var choices: JSONValue?
    var world: World?
    var closed: String?
    var busy: Bool?
}

nonisolated private extension JSONValue {
    func mapStrings(_ change: (String) -> String) -> JSONValue {
        switch self {
        case .string(let string): .string(change(string))
        case .array(let array): .array(array.map { $0.mapStrings(change) })
        case .object(let object): .object(object.mapValues { $0.mapStrings(change) })
        default: self
        }
    }
}
