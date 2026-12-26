import CoreKit
import Foundation
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "SwarmPages")

/// The engine's answer to a page: a result in the form the page's script
/// reads, or an error.
nonisolated enum SwarmAnswer: Equatable, Sendable {
    case result(Data)
    case error(PageRefusal)
}

/// Serves `window.swarm` (freedom-core's design 0015). The engine does what
/// a page asks for and holds what a site may; this asks the user where the
/// site may not yet, and writes down what they agreed to. The order of the
/// questions, and the words of the refusals, are the desktop's.
@MainActor
final class SwarmPages {
    /// A request of a page's until it is answered.
    private final class Asked {
        let method: SwarmMethod
        let params: TypedValue
        let parts: [SwarmParent.Part]
        let document: PageDocument
        weak var host: (any PageHost)?
        var work: Task<Void, Never>?
        /// Ends it. The user is given their time, so it goes when they are
        /// asked something.
        var timer: Task<Void, Never>?
        /// What the page's site hears once the page has its answer.
        var isNewConnection = false
        private var answer: ((SwarmAnswer) -> Void)?

        init(
            _ method: SwarmMethod, _ params: TypedValue, _ parts: [SwarmParent.Part], _ host: any PageHost,
            _ document: PageDocument, answer: @escaping (SwarmAnswer) -> Void
        ) {
            (self.method, self.params, self.parts) = (method, params, parts)
            (self.host, self.document, self.answer) = (host, document, answer)
        }

        nonisolated deinit {}

        /// The first one counts.
        func finish(_ answer: SwarmAnswer) {
            timer?.cancel()
            self.answer?(answer)
            self.answer = nil
        }
    }

    /// Whether a document's site has a manifest, and what the user says to
    /// it: once per document.
    private final class ManifestCheck {
        let isConnecting: Bool
        var work: Task<Bool, Error>?
        /// Those that wait for it wait for the user once it has a question.
        var asked: [Asked]
        var hasQuestion = false { didSet { asked.forEach { $0.timer?.cancel() } } }

        init(isConnecting: Bool, for asked: Asked) { (self.isConnecting, self.asked) = (isConnecting, [asked]) }

        nonisolated deinit {}
    }

    private let runtime: CoreRuntime
    private let pages: CorePages
    private let sites: SwarmSites
    private let wallet: PhoneWallet
    private let stores: SwarmStores
    private let parents: SwarmParents
    private let subscriptions: SwarmSubscriptionRegistry
    private let readManifest: @Sendable (URL) async throws -> (status: Int, body: Data)
    /// Takes the user to where publishing is set up, for a page that wanted
    /// to publish.
    private let setUp: (_ reason: String) -> Void

    /// By the documents' numbers.
    private var asked: [Int: [Asked]] = [:]
    private var checks: [Int: ManifestCheck] = [:]
    /// The last request for a share, by site.
    private var shares: [String: Task<Void, Never>] = [:]

    init(
        runtime: CoreRuntime, pages: CorePages, sites: SwarmSites, wallet: PhoneWallet, parents: SwarmParents,
        subscriptions: SwarmSubscriptionRegistry,
        readManifest: @escaping @Sendable (URL) async throws -> (status: Int, body: Data),
        setUp: @escaping (_ reason: String) -> Void
    ) {
        (self.runtime, self.pages, self.sites, self.wallet) = (runtime, pages, sites, wallet)
        (self.parents, self.subscriptions, self.readManifest, self.setUp) = (parents, subscriptions, readManifest, setUp)
        stores = SwarmStores(runtime: runtime)
    }

    // MARK: - A page's request

    /// More than a page has at once.
    private static let mostAsked = 64
    /// All bytes of one request, as many as `swarm_publishFiles` takes.
    private static let mostBytes = 50 << 20 + 64 << 10

    /// Does `name` for the page `host` shows, and calls `answer` once. `read`
    /// gets the bytes that `params` only name, as the engine takes them.
    func request(
        _ name: String, _ params: TypedValue, from host: any PageHost,
        read: @escaping @Sendable (_ part: Int, _ from: Int, _ count: Int) async throws -> Data,
        answer: @escaping (SwarmAnswer) -> Void
    ) {
        guard let method = SwarmMethod(name: name) else {
            return answer(.error(.init(4200, "Unknown method" + (name.utf8.count > 128 ? "" : ": \(name)"))))
        }
        // The page's script writes them so. Whoever writes to the app past it
        // would have the engine give up on all pages.
        guard let named = params.parts, named.allSatisfy({ (0..<named.count).contains($0) && (0...Self.mostBytes).contains($1) }),
              named.values.reduce(0, +) <= Self.mostBytes else { return answer(.error(.invalid)) }
        let parts = named.sorted { $0.key < $1.key }.map { part, length in
            SwarmParent.Part.page(length: length) { try await read(part, $0, $1) }
        }
        guard let document = host.document else { return answer(.error(.noAddress)) }
        guard asked[document.navigation]?.count ?? 0 < Self.mostAsked else { return answer(.error(.tooMuch)) }
        pages.see(host)
        let ask = Asked(method, params, parts, host, document, answer: answer)
        asked[document.navigation, default: []].append(ask)
        ask.timer = Task { [weak ask] in
            guard (try? await Task.sleep(for: method.patience)) != nil, let ask else { return }
            ask.finish(.error(.late))
            ask.work?.cancel()
        }
        ask.work = Task {
            let answer = await self.answer(ask)
            ask.finish(answer)
            asked[document.navigation]?.removeAll { $0 === ask }
            if asked[document.navigation]?.isEmpty == true { asked[document.navigation] = nil }
            // The page has its answer first.
            if ask.isNewConnection { pages.tell(document.key, .swarm("connect", ["origin": .string(document.key)])) }
        }
    }

    /// The document is no longer shown, and with it goes all that is its.
    func left(_ navigation: Int) {
        for ask in asked.removeValue(forKey: navigation) ?? [] {
            ask.timer?.cancel()
            ask.work?.cancel()
        }
        checks.removeValue(forKey: navigation)?.work?.cancel()
        subscriptions.cancelByOwner(navigation)
    }

    private func answer(_ ask: Asked) async -> SwarmAnswer {
        do {
            return .result(try await serve(ask))
        } catch let refusal as PageRefusal {
            if ask.method.isWrite, refusal.code == 4900, let reason = refusal.reason,
               ["node-stopped", "node-not-ready", "ultra-light-mode", "no-usable-stamps"].contains(reason),
               ask.host?.document == ask.document {
                setUp(reason)
            }
            return .error(refusal)
        } catch let error as SwarmStoreError {
            return .error(.failed(error.message))
        } catch let error as CoreError {
            switch error.code {
            case "busy": return .error(.init(4900, "busy", reason: "busy"))
            case "deadline": return .error(.late)
            case "old_app_pending": return .error(.failed("Open your wallet in the app once, then try again"))
            // It may have been done.
            case CoreError.stateUnknown: return .error(.init(-32603, "Internal error", ["outcome": "unknown"]))
            default:
                log.error("\(ask.method.rawValue, privacy: .public): \(error.code, privacy: .public)")
                return .error(.failed("Internal error"))
            }
        } catch {
            return .error(.failed("Swarm isn't available"))
        }
    }

    private func serve(_ ask: Asked) async throws -> Data {
        guard ask.method.tier == .open || ask.method.tier == .leave || !ask.document.key.isEmpty else {
            throw PageRefusal.noAddress
        }
        switch ask.method.tier {
        case .open, .known: return try await send(ask)
        case .leave: return try leave(ask)
        case .connect: return try await connect(ask)
        case .status:
            _ = try await connected(ask)
            try await sites.touch(ask.document)
            return try await send(ask)
        case .publish: return try await publish(ask)
        case .feeds: return try await write(ask, by: .feeds)
        case .signing: return try await write(ask, by: .signing)
        case .messaging: return try await message(ask)
        case .share: return try await share(ask)
        case .storage: return try await store(ask)
        }
    }

    // MARK: - Connecting

    private func connect(_ ask: Asked) async throws -> Data {
        let wasConnected = try await site(of: ask) != nil
        try await checkManifest(for: ask, isConnecting: true)
        if try await site(of: ask) != nil {
            try await sites.touch(ask.document)
        } else {
            _ = try await agree(.swarm(.connect), ask, else: .init(4001, "User rejected Swarm access"))
            // Another of the site's pages may have been faster.
            if try await site(of: ask) == nil { try await sites.give(.connection, to: ask.document) }
        }
        let answer = try await send(ask, params: TypedValue([:]))
        ask.isNewConnection = !wasConnected
        return answer
    }

    /// The site, after it had its say about what it needs.
    private func connected(_ ask: Asked) async throws -> SwarmSite {
        try await checkManifest(for: ask, isConnecting: false)
        guard let site = try await site(of: ask) else { throw PageRefusal.notConnected(to: "swarm") }
        return site
    }

    private func site(of ask: Asked) async throws -> SwarmSite? {
        do {
            return try await sites.site(ask.document.key)
        } catch let error as CoreError where error.code != "old_app_pending" {
            throw PageRefusal(4900, "Swarm permissions are not available", reason: "grants_unavailable")
        }
    }

    // MARK: - A site's manifest

    /// A failed check is done again for the next request. A "no" stands for
    /// as long as the document does.
    private func checkManifest(for ask: Asked, isConnecting: Bool) async throws {
        let number = ask.document.navigation
        let check: ManifestCheck
        if let known = checks[number], known.isConnecting || !isConnecting {
            check = known
            check.asked.append(ask)
            if check.hasQuestion { ask.timer?.cancel() }
        } else {
            check = ManifestCheck(isConnecting: isConnecting, for: ask)
            checks[number] = check
            check.work = Task { [weak check] in
                try await self.manifestAllows(ask, isConnecting) { check?.hasQuestion = true }
            }
        }
        defer { check.asked.removeAll { $0 === ask } }
        let allows: Bool
        do {
            allows = try await check.work?.value == true
        } catch {
            if checks[number] === check { checks[number] = nil }
            throw error
        }
        guard allows else { throw PageRefusal.rejected }
    }

    private func manifestAllows(_ ask: Asked, _ isConnecting: Bool, opens: () -> Void) async throws -> Bool {
        guard let host = ask.host, let address = host.address else { return true }
        let (key, document) = (ask.document.key, ask.document)
        let parent = SwarmParent(session: try await runtime.run().session, manifest: readManifest)
        let check = try await stores.checkManifest(of: key, at: address, isConnecting: isConnecting, as: parent, in: parents)
        switch check.kind {
        case "consent": break
        case "unresolved": throw PageRefusal(4900, "Could not refresh this app’s permission manifest")
        default: return true
        }
        guard let token = check.token, let model = check.model else { throw PageRefusal.failed("Internal error") }
        // The engine keeps it until it is told.
        defer { Task { try await stores.releaseManifest(token) } }
        let wasConnected = try await site(of: ask) != nil
        let decision = await pages.ask(.swarm(.manifest(model)), by: host, for: document, opens: opens)
        let outcome: String = switch decision {
        case .approved(let choices): choices["outcome"] == "individual" ? "individual" : "allow"
        case .rejected: "deny"
        case .closed: throw PageRefusal.rejected
        }
        // The rules for feeds and signatures are for the site's key, which only
        // an open wallet has. Without it the site is asked about them later.
        if outcome == "allow", model.changed.contains(where: { ["feeds", "signing"].contains($0.key) }) {
            do { try await unlockIfThereIsOne(for: ask) } catch is PageRefusal {}
        }
        guard try await stores.decideManifest(of: key, token, outcome) else { return false }
        // It connects the site as well. Asked to connect, the page is told
        // so by its answer.
        if !isConnecting, !wasConnected, try await site(of: ask) != nil { ask.isNewConnection = true }
        return true
    }

    // MARK: - What the user is asked

    /// Returns what they picked, or throws `refusal`.
    private func agree(_ kind: CorePrompt.Kind, _ ask: Asked, else refusal: PageRefusal = .rejected) async throws -> JSONValue {
        guard let host = ask.host else { throw CancellationError() }
        let decision = await pages.ask(kind, by: host, for: ask.document) { ask.timer?.cancel() }
        guard case .approved(let choices) = decision else { throw refusal }
        return choices
    }

    /// The same, for what the user can agree to once and for all.
    private func agree(
        _ question: SwarmQuestion, orAlwaysBy rule: SwarmSite.Rule, _ ask: Asked, else refusal: PageRefusal = .rejected
    ) async throws {
        let choices = try await agree(.swarm(question), ask, else: refusal)
        if choices["alwaysAllow"] == true { try await sites.give(.rule(rule), to: ask.document) }
    }

    /// The wallet locks itself, so a page may well find it closed.
    private func unlock(for ask: Asked) async throws {
        try await wallet.read()
        guard wallet.state != .unlocked else { return }
        let refusal = PageRefusal(4001, "User cancelled unlock")
        _ = try await agree(.unlock, ask, else: refusal)
        guard wallet.state == .unlocked else { throw refusal }
    }

    // MARK: - Publishing

    private func publish(_ ask: Asked) async throws -> Data {
        let site = try await connected(ask)
        // Whether the chunk is signed by one of the wallet's own keys, only
        // an open one can say.
        if ask.method == .publishSingleOwnerChunk { try await unlockIfThereIsOne(for: ask) }
        let isRuled = site.has(.publish)
        if !isRuled {
            try await agree(
                .publish(PublishView(ask.method, ask.params)), orAlwaysBy: .publish, ask,
                else: .init(4001, "User rejected publish")
            )
        }
        try await sites.touch(ask.document)
        return try await send(ask, isRuled: isRuled)
    }

    private func unlockIfThereIsOne(for ask: Asked) async throws {
        try await wallet.read()
        if wallet.state == .locked { try await unlock(for: ask) }
    }

    // MARK: - Feeds and signatures

    private nonisolated struct Keys: Decodable { let publicKeys: [String] }

    /// Also asks which identity the site gets, if it has none yet.
    private func write(_ ask: Asked, by rule: SwarmSite.Rule) async throws -> Data {
        let key = ask.document.key
        _ = try await connected(ask)
        let keys = ask.method == .deriveSharedSecrets ? (try await describe(ask) as Keys).publicKeys : []
        try await unlock(for: ask)
        // Whose key a rule is for, only an open wallet can say.
        guard let site = try await site(of: ask) else { throw PageRefusal.notConnected(to: "swarm") }
        if site.isCovered(by: rule), try await stores.mayWriteFeeds(key) {
            try await sites.touch(ask.document)
            do {
                return try await send(ask, isRuled: true)
            } catch let refusal as PageRefusal where refusal.reason == "not_auto_approved" {
                // The feed has another key than the site, or the user took
                // the rule back just now. Nothing was written.
            }
        }
        var isLast = false
        while true {
            let owner = try await pickIdentity(for: ask, keys: keys, rule: rule)
            try await sites.touch(ask.document)
            do {
                return try await send(ask, isRuled: false, owner: owner)
            } catch let refusal as PageRefusal where refusal.reason == "signer_changed" && !isLast {
                // Somebody else would have signed than the user was shown.
                isLast = true
            }
        }
    }

    /// Who signs `ask`, where the user has nothing to pick: a feed that is
    /// there. Nil if they have.
    private func signer(of ask: Asked) async throws -> FeedSigner? {
        let name: String?
        switch ask.method {
        case .updateFeed: name = ask.params["feedId"]?.string
        case .writeFeedEntry: name = ask.params["name"]?.string
        default: return nil
        }
        let nobody = FeedSigner(identityId: nil, owner: nil, storedOwner: nil)
        guard let name else { return nobody }
        return try await stores.signer(ofFeed: name, of: ask.document.key) ?? nobody
    }

    /// As the one the user agreed to, it lets nobody sign.
    private static let nobody = "0x" + String(repeating: "0", count: 40)

    /// Returns the address of the key that the user agreed to.
    private func pickIdentity(for ask: Asked, keys: [String], rule: SwarmSite.Rule) async throws -> String {
        let key = ask.document.key
        // The user agrees to exactly what they were shown. If the new
        // identity's key was given away meanwhile, they are asked again.
        var turn = 0
        while true {
            turn += 1
            let new = try await stores.newIdentity(for: key)
            let known = try await stores.identities(of: key)
            var publisher: SwarmIdentity?
            if let signer = try await signer(of: ask) {
                // Without a feed, or a key for it, there is nothing to agree
                // to. The engine says to the page what is wrong.
                guard let owner = signer.publisher,
                      let its = known.identities.first(where: { $0.id == signer.identityId && $0.owner == owner })
                else { return Self.nobody }
                publisher = its
            }
            let view = FeedView(ask.method, ask.params, keys: keys, known, new: new, publisher: publisher)
            let refusal = PageRefusal(4001, "User rejected feed access")
            let choices = try await agree(.swarm(.feed(view)), ask, else: refusal)
            let picked = choices["identity"]?.string ?? view.active
            guard let identity = view.choices.first(where: { $0.id == picked }), view.mayUse(identity) else {
                throw refusal
            }
            let isAlways = choices["alwaysAllow"] == true
            // For a feed's own key, the site goes on with the one it has,
            // unless the user makes a rule: that is for the key it has then.
            if publisher != nil, !isAlways {
                try await stores.letWriteFeeds(key)
                return identity.owner ?? Self.nobody
            }
            do {
                try await stores.letWriteFeeds(key, as: identity, isNew: identity.id == new.id)
            } catch let error as SwarmStoreError where error.code == "identity_taken" && turn < 3 {
                continue
            }
            if isAlways { try await sites.give(.rule(rule), to: ask.document) }
            return identity.owner ?? Self.nobody
        }
    }

    // MARK: - Messages

    private func message(_ ask: Asked) async throws -> Data {
        // Said before anything is asked, so that nobody agrees to what then
        // fails.
        if ask.method == .subscribe, ["pss", "gsoc"].contains(ask.params["kind"]?.string),
           let history = ask.params["history"], !history.isUndefined, history.bool == nil {
            throw PageRefusal(-32602, "history must be a boolean", reason: "invalid_params")
        }
        let site = try await connected(ask)
        let isRuled = ask.method.isMessage && site.mayMessage && site.has(.messaging)
        if !site.mayMessage {
            _ = try await agree(.swarm(.messaging(MessagingView(ask.method, ask.params, isGrant: true))), ask)
            try await sites.give(.messaging, to: ask.document)
        } else if ask.method.isMessage, !isRuled {
            try await agree(
                .messaging(MessagingView(ask.method, ask.params, isGrant: false)), orAlwaysBy: .messaging, ask
            )
        }
        try await sites.touch(ask.document)
        return try await send(ask, isRuled: ask.method.isMessage ? isRuled : nil)
    }

    private func subscribe(_ ask: Asked, _ kind: String, _ topic: String, _ history: Bool) async throws -> String {
        guard let host = ask.host, host.document == ask.document else { throw CancellationError() }
        do {
            return try await subscriptions.subscribe(
                origin: ask.document.key, owner: ask.document.navigation, kind: kind, key: topic, history: history
            ) { [weak host, document = ask.document] message in
                guard let host, host.document == document else { return }
                host.hear(.swarm("message", JSONValue(message) ?? .null))
            }
        } catch let error as SwarmSubscriptionRegistry.RegistryError {
            throw SwarmSubscriptionFailure(error)
        }
    }

    /// The same answer whatever it names, so that nobody can look for
    /// others'.
    private func leave(_ ask: Asked) throws -> Data {
        guard let id = ask.params["subscriptionId"]?.string else {
            throw PageRefusal(-32602, "subscriptionId is required", reason: "invalid_params")
        }
        subscriptions.cancel(id, of: ask.document.navigation)
        return try JSONEncoder().encode(TypedValue(["unsubscribed": .init(true)]))
    }

    // MARK: - What others share with the user

    private func share(_ ask: Asked) async throws -> Data {
        _ = try await connected(ask)
        let isRuled = try await inTurn(ask.document.key) {
            // Read in its turn: the one before it may have answered this too.
            let view: ShareView = try await self.describe(ask)
            if view.granted { return true }
            let choices = try await self.agree(.swarm(.share(view)), ask)
            if choices["alwaysAllow"] == true { try await self.sites.give(.publisher(view.publisher), to: ask.document) }
            return false
        }
        try await sites.touch(ask.document)
        return try await send(ask, isRuled: isRuled)
    }

    /// One at a time for each site.
    private func inTurn<Answer>(_ key: String, _ work: () async throws -> Answer) async throws -> Answer {
        let (turn, done) = AsyncStream.makeStream(of: Never.self)
        let before = shares[key]
        let mine = Task {
            await before?.value
            for await _ in turn {}
        }
        shares[key] = mine
        defer {
            done.finish()
            if shares[key] == mine { shares[key] = nil }
        }
        await before?.value
        try Task.checkCancellation()
        return try await work()
    }

    // MARK: - Storage for the node

    private func store(_ ask: Asked) async throws -> Data {
        let site = try await connected(ask)
        // One that has only just been given answers nothing by itself.
        if !site.mayAskForStorage {
            _ = try await agree(.swarm(.storage(.access)), ask)
            try await sites.give(.storage, to: ask.document)
        }
        if ask.method.needsWallet { try await unlock(for: ask) }
        var isRuled: Bool?
        let mayRule = site.mayAskForStorage && site.has(.storage)
        switch ask.method {
        case .addBatch:
            let batch: StorageView.Batch = try await describe(ask)
            // The first time is always the user's.
            isRuled = mayRule && batch.addedBefore
            if isRuled == false { try await agree(.storage(.add(batch)), orAlwaysBy: .storage, ask) }
        case .signIn:
            isRuled = mayRule
            if isRuled == false { try await agree(.storage(.signIn), orAlwaysBy: .storage, ask) }
        default: break
        }
        try await sites.touch(ask.document)
        return try await send(ask, isRuled: isRuled)
    }

    // MARK: - To the engine

    /// What the user should know of a request, as the engine reads it.
    private func describe<View: Decodable>(_ ask: Asked) async throws -> View {
        do {
            return try JSONDecoder().decode(TypedValue.self, from: try await send(ask, as: "swarm.describe")).decoded()
        } catch let error as DecodingError {
            log.fault("a description can't be read: \(error)")
            throw PageRefusal.failed("Internal error")
        }
    }

    /// `isRuled` says how the user has agreed: by a rule of theirs, or just
    /// now. Nil if it isn't a matter of that. `owner` is whose key they agreed
    /// to: no other signs.
    private func send(
        _ ask: Asked, as engineMethod: String = "swarm.request", params: TypedValue? = nil, isRuled: Bool? = nil,
        owner: String? = nil
    ) async throws -> Data {
        try Task.checkCancellation()
        let run = try await runtime.run()
        let milliseconds = Int(ask.method.patience / .milliseconds(1))
        let request = Request(
            method: TypedValue(ask.method.name), params: params ?? ask.params,
            approval: isRuled.map { $0 ? "auto" : "user" }, approved_owner: owner,
            deadline_ms: milliseconds
        )
        let subscriber = ask.method != .subscribe ? nil : SwarmParent.Subscriber { [weak self] kind, topic, history in
            guard let self else { throw CancellationError() }
            return try await self.subscribe(ask, kind, topic, history)
        }
        let parent = SwarmParent(
            session: run.session, parts: ask.parts,
            // It says whether the node is there.
            waitsForNode: ask.method != .getCapabilities, subscriber: subscriber
        )
        let answer = try await parents.with(parent) { begun in
            try await run.session.members(
                engineMethod, request, as: .page(ask.document.context), deadline: .session(milliseconds), begun: begun
            )
        }
        if let result = answer["result_typed"] {
            if engineMethod == "swarm.request", ask.method.usesWallet { wallet.touch() }
            return result
        }
        let refusal: Refusal = try answer.read("error_typed", as: TypedValue.self).decoded()
        throw PageRefusal(
            refusal.code, run.endpoints.withoutSecrets(refusal.message),
            refusal.data?.mapStrings(run.endpoints.withoutSecrets)
        )
    }

    nonisolated private struct Request: Encodable, Sendable {
        let method, params: TypedValue
        let approval, approved_owner: String?
        let deadline_ms: Int
    }

    nonisolated private struct Refusal: Decodable, Sendable {
        let code: Int
        let message: String
        let data: JSONValue?
    }
}

private extension SwarmSubscriptionFailure {
    init(_ error: SwarmSubscriptionRegistry.RegistryError) {
        self = switch error {
        case .tooManySubscriptions(let limit):
            .init(reason: "too_many_subscriptions", message: "Origin has reached the maximum of \(limit) subscriptions")
        case .nodeSubscriptionLimit:
            .init(reason: "node_subscription_limit", message: "The Swarm node takes no more subscriptions for now")
        case .subscriptionCancelled:
            .init(reason: "subscription_cancelled", message: "Subscription was cancelled before it was established")
        case .unreachable: .init(reason: nil, message: "Could not reach the Swarm node")
        }
    }
}
