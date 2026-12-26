import CoreKit
import Foundation
import Observation

/// A site that may use Swarm, and what it may do without asking.
nonisolated struct SwarmSite: Decodable, Equatable, Identifiable, Sendable {
    /// What it may do from now on without the user being asked each time.
    enum Rule: String, CaseIterable, Sendable { case publish, feeds, signing, messaging, storage }

    private struct Rules: Decodable, Equatable, Sendable {
        let publish, feeds, signing, messaging, storage: Bool?
    }

    private struct Granted: Decodable, Equatable, Sendable { let grantedAt: Double? }

    private struct Storage: Decodable, Equatable, Sendable {
        struct Batch: Decodable, Equatable, Sendable {}

        let grantedAt: Double?
        let batches: [String: Batch]?
    }

    /// What its permissions are under.
    let origin: String
    private let connectedAt: Double
    private let lastUsed: Double
    private let autoApprove: Rules?
    private let messaging: Granted?
    private let storage: Storage?
    private let act: [String: Granted]?
    private let feedsSignerMatches, signingSignerMatches: Bool?

    var id: String { origin }
    var connected: Date { Date(timeIntervalSince1970: connectedAt / 1000) }
    var used: Date { Date(timeIntervalSince1970: lastUsed / 1000) }

    /// It may send and get messages, if not without asking.
    var mayMessage: Bool { messaging != nil }
    /// It knows of the storage, and may ask to add some.
    var mayAskForStorage: Bool { storage?.grantedAt != nil }
    /// How many batches of storage it has paid for.
    var paidBatches: Int { storage?.batches?.count ?? 0 }
    /// Whose shares it may open, by their public keys.
    var publishers: [String] { (act ?? [:]).keys.sorted() }

    func has(_ rule: Rule) -> Bool {
        switch rule {
        case .publish: autoApprove?.publish == true
        case .feeds: autoApprove?.feeds == true
        case .signing: autoApprove?.signing == true
        case .messaging: autoApprove?.messaging == true
        case .storage: autoApprove?.storage == true
        }
    }

    /// Whether it signs with the key now that the user made `rule` for. Nil
    /// where that doesn't matter, or can't be told while the wallet is locked.
    private func isForItsKey(_ rule: Rule) -> Bool? {
        switch rule {
        case .feeds: feedsSignerMatches
        case .signing: signingSignerMatches
        case .publish, .messaging, .storage: nil
        }
    }

    /// The user isn't asked.
    func isCovered(by rule: Rule) -> Bool {
        has(rule) && (rule == .feeds || rule == .signing ? isForItsKey(rule) == true : true)
    }

    /// It has `rule` for a key it doesn't sign with now, so it asks.
    func isForAnotherKey(_ rule: Rule) -> Bool { has(rule) && isForItsKey(rule) == false }
}

/// What a site's manifest asked for, and what the user said to it.
nonisolated struct SiteManifest: Decodable, Equatable, Sendable {
    struct App: Decodable, Equatable, Sendable { let name: String? }

    enum Decision: String, Decodable, Sendable {
        /// The site has what the manifest lists.
        case managed
        /// It asks each time.
        case individual
    }

    private struct Said: Decodable, Equatable, Sendable { let decision: Decision }
    private struct Receipt: Decodable, Equatable, Sendable { let decidedAt: Double; let outcome: Decision }

    let app: App?
    private let acknowledged: [String: Said]?
    private let receipts: [Receipt]?

    /// By the names the manifest has for them: `publish`, `feeds`, …
    var capabilities: [(name: String, decision: Decision)] {
        (acknowledged ?? [:]).sorted { $0.key < $1.key }.map { ($0.key, $0.value.decision) }
    }

    var last: (decision: Decision, at: Date)? {
        receipts?.last.map { ($0.outcome, Date(timeIntervalSince1970: $0.decidedAt / 1000)) }
    }
}

/// The sites that may use Swarm, as the engine has them. Pages hear here that
/// they no longer may, whoever took it back.
@MainActor
@Observable
final class SwarmSites: CoreListener {
    /// The one that was used last comes first.
    private(set) var all: [SwarmSite] = []

    @ObservationIgnored private let grants: SiteGrants<SwarmSite>
    @ObservationIgnored private let stores: SwarmStores
    @ObservationIgnored private let pages: CorePages
    @ObservationIgnored private let subscriptions: SwarmSubscriptionRegistry
    /// Nil until the engine has said it once.
    @ObservationIgnored private var known: [String: SwarmSite]?

    init(runtime: CoreRuntime, pages: CorePages, subscriptions: SwarmSubscriptionRegistry) {
        grants = SiteGrants(runtime: runtime, store: "swarm")
        stores = SwarmStores(runtime: runtime)
        self.pages = pages
        self.subscriptions = subscriptions
        runtime.add(self)
    }

    func began(_ run: CoreRuntime.Run) { if run.oldApp == .done { readAgain() } }
    func ended(_: CoreEnd) {}

    func heard(_ event: CoreEvent) { if grants.hasChanged(event) { readAgain() } }

    private func readAgain() { Task { try? await read() } }

    /// The site as the engine has it now, or nil if it isn't connected.
    func site(_ key: String) async throws -> SwarmSite? { try await grants.site(key) }

    private func read() async throws {
        all = try await grants.all()
        let sites = Dictionary(all.map { ($0.origin, $0) }) { first, _ in first }
        for (key, site) in known ?? [:] {
            if sites[key]?.mayMessage != true, site.mayMessage { subscriptions.cancelByOrigin(key) }
            if sites[key] == nil { pages.tell(key, .swarm("disconnect", ["origin": .string(key)])) }
        }
        known = sites
    }

    // MARK: - Giving, for a page

    /// What the user has just agreed to, for the page that asked.
    nonisolated enum Gift: Sendable {
        case connection, messaging, storage
        case rule(SwarmSite.Rule)
        /// To open whatever they share.
        case publisher(String)

        fileprivate var change: JSONValue {
            switch self {
            case .connection: ["op": "connect"]
            case .messaging: ["op": "messaging"]
            case .storage: ["op": "storage"]
            case .rule(let rule): ["op": "flag", "flag": .string(rule.rawValue)]
            case .publisher(let key): ["op": "act", "publisher": .string(key)]
            }
        }
    }

    func give(_ gift: Gift, to document: PageDocument) async throws {
        try await grants.give(gift.change, to: document)
    }

    func touch(_ document: PageDocument) async throws { try await grants.touch(document) }

    // MARK: - Taking back

    /// The site can ask again at any time.
    func disconnect(_ key: String) async throws { try await revoke(key, "grant") }
    func stopMessages(_ key: String) async throws { try await revoke(key, "messaging") }
    func stopStorage(_ key: String) async throws { try await revoke(key, "storage") }
    func stop(_ rule: SwarmSite.Rule, of key: String) async throws {
        try await revoke(key, ["flag": .string(rule.rawValue)])
    }

    func forget(_ publisher: String, of key: String) async throws {
        try await revoke(key, ["act": .string(publisher)])
    }

    // MARK: - Its manifest

    /// Nil where it has none, or the user hasn't been asked yet.
    func manifest(of key: String) async throws -> SiteManifest? { try await stores.manifest(of: key) }

    func askEachTime(for capability: String, of key: String) async throws {
        try await stores.askEachTime(for: capability, of: key)
        try await read()
    }

    private func revoke(_ key: String, _ what: JSONValue) async throws {
        try await grants.revoke(what, of: key)
        try await read()
    }
}
