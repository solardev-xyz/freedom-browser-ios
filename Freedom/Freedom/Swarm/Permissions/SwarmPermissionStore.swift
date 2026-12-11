import Foundation
import Observation
import OSLog
import SwiftData

private let log = Logger(subsystem: "com.browser.Freedom", category: "SwarmPermissionStore")

/// Who is changing a grant. Manifest projections (`SwarmManifestStore`)
/// pass `.manifest` so they don't count as the user overriding the
/// manifest; everything else is `.user` and detaches manifest
/// ownership of the touched projection.
enum SwarmMutationSource {
    case user
    case manifest
}

/// Persisted swarm-connection grants. Mirrors `PermissionStore` (wallet)
/// in shape — every router/bridge call hits `isConnected` on the hot
/// path, so reads come from an in-memory `Set<String>`, writes go through
/// SwiftData and keep the set in sync.
///
/// Revoke posts `.swarmPermissionRevoked` with the origin key in
/// `userInfo["origin"]`; WP4's bridge subscribes and emits a JS-side
/// `disconnect` event to any tab whose origin matches.
@MainActor
@Observable
final class SwarmPermissionStore {
    @ObservationIgnored private let context: ModelContext
    /// Observed (not ignored) so the connected-sites list follows grants
    /// and revokes; read on the hot path through `isConnected`.
    private var connectedOrigins: Set<String>
    /// Bumped on every saved change, so views showing per-origin flags
    /// (which are SwiftData fetches, not observed) refresh.
    private(set) var revision = 0
    /// Fired after a `.user`-sourced change, with the manifest projection
    /// key that changed (`connection`, `messagingGrant`, `autoApprove.*`).
    @ObservationIgnored var onUserMutation: ((_ origin: String, _ projection: String) -> Void)?

    init(context: ModelContext) {
        self.context = context
        let descriptor = FetchDescriptor<SwarmPermission>()
        let fetched = (try? context.fetch(descriptor)) ?? []
        self.connectedOrigins = Set(fetched.map(\.origin))
    }

    /// An existing row keeps its auto-approve flags; `revoke` (which
    /// deletes the row) is the only path that resets them. Re-granting
    /// after revoke therefore starts fresh on connection-level state.
    /// Feed identity (`SwarmFeedIdentity`) survives revoke separately.
    func grant(origin: String) {
        if let existing = fetch(origin: origin) {
            existing.lastUsedAt = .now
        } else {
            context.insert(SwarmPermission(origin: origin))
        }
        connectedOrigins.insert(origin)
        save()
    }

    func revoke(origin: String, source: SwarmMutationSource = .user) {
        guard let existing = fetch(origin: origin) else { return }
        context.delete(existing)
        connectedOrigins.remove(origin)
        save()
        NotificationCenter.default.post(
            name: .swarmPermissionRevoked,
            object: nil,
            userInfo: ["origin": origin]
        )
        notify(origin: origin, projection: "connection", source: source)
    }

    func isConnected(_ origin: String) -> Bool {
        connectedOrigins.contains(origin)
    }

    /// When the site connected; `nil` when it isn't.
    func connectedAt(_ origin: String) -> Date? {
        guard isConnected(origin) else { return nil }
        return fetch(origin: origin)?.connectedAt
    }

    /// Every connected origin, for Settings → Swarm → Connected sites.
    var connectedOriginKeys: [String] {
        connectedOrigins.sorted()
    }

    func touchLastUsed(origin: String) {
        guard let permission = fetch(origin: origin) else { return }
        permission.lastUsedAt = .now
        save()
    }

    /// Read by the bridge before parking a `swarm_publishData` /
    /// `swarm_publishFiles` approval — `true` skips the sheet. Single
    /// SwiftData fetch per publish call; not cached because publish
    /// frequency is bounded by user clicks.
    func isAutoApprovePublish(origin: String) -> Bool {
        fetch(origin: origin)?.autoApprovePublish ?? false
    }

    /// Set by the publish sheet's auto-approve toggle when the user
    /// approves with the toggle on. No-op if the origin has no grant
    /// yet — auto-approve only meaningful for connected origins.
    func setAutoApprovePublish(origin: String, enabled: Bool, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.autoApprovePublish != enabled else { return }
        permission.autoApprovePublish = enabled
        save()
        notify(origin: origin, projection: "autoApprove.publish", source: source)
    }

    /// Mirrors `isAutoApprovePublish` for the feed-write surface
    /// (`swarm_createFeed` / `_updateFeed` / `_writeFeedEntry`). The
    /// first-ever feed grant for an origin always shows the sheet
    /// regardless — the bridge handler decides on grant existence
    /// (`SwarmFeedIdentity` row presence), not on this flag.
    func isAutoApproveFeeds(origin: String) -> Bool {
        fetch(origin: origin)?.autoApproveFeeds ?? false
    }

    func setAutoApproveFeeds(origin: String, enabled: Bool, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.autoApproveFeeds != enabled else { return }
        permission.autoApproveFeeds = enabled
        save()
        notify(origin: origin, projection: "autoApprove.feeds", source: source)
    }

    // MARK: - Feed grant and signing tier

    /// SWIP §"Permission Tiers": the feeds and signing tiers share one
    /// feed grant, acquired by the first call of either. Lives on the
    /// connection row, so a disconnect revokes it (SWIP §"Permission
    /// Lifecycle" 5) while the publisher identity survives.
    func hasFeedGrant(_ origin: String) -> Bool {
        fetch(origin: origin)?.feedGrantedAt != nil
    }

    /// No-op without a connection row.
    func grantFeeds(origin: String, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin), permission.feedGrantedAt == nil else { return }
        permission.feedGrantedAt = .now
        save()
        notify(origin: origin, projection: "feedGrant", source: source)
    }

    /// Withdraws the feed grant (a manifest that stops declaring feeds
    /// and signing) but keeps the connection and the identity.
    func revokeFeeds(origin: String, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin), permission.feedGrantedAt != nil else { return }
        permission.feedGrantedAt = nil
        save()
        notify(origin: origin, projection: "feedGrant", source: source)
    }

    func isAutoApproveSigning(origin: String) -> Bool {
        fetch(origin: origin)?.autoApproveSigning ?? false
    }

    func setAutoApproveSigning(origin: String, enabled: Bool, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin), permission.autoApproveSigning != enabled else { return }
        permission.autoApproveSigning = enabled
        save()
        notify(origin: origin, projection: "autoApprove.signing", source: source)
    }

    /// One-time move to the split tiers. Before it, the feed grant was the
    /// identity row and signing shared the feeds auto-approve, so every
    /// connected origin with an identity held the grant, and auto-approved
    /// signing exactly when it auto-approved feeds. Carries both over, so
    /// nothing prompts that didn't before. Returns whether it ran.
    @discardableResult
    func migrateToSplitFeedTiers(hasIdentity: (String) -> Bool, defaults: UserDefaults = .standard) -> Bool {
        let key = "swarm.permissions.splitFeedTiers.v1"
        guard !defaults.bool(forKey: key) else { return false }
        let rows = (try? context.fetch(FetchDescriptor<SwarmPermission>())) ?? []
        for row in rows {
            if row.feedGrantedAt == nil, hasIdentity(row.origin) { row.feedGrantedAt = row.connectedAt }
            if row.autoApproveFeeds { row.autoApproveSigning = true }
        }
        save()
        defaults.set(true, forKey: key)
        return true
    }

    // MARK: - Messaging tier (SWIP messaging extension)

    /// `true` once the user has approved the messaging-tier grant.
    /// Checked before every messaging method; the bridge prompts and
    /// calls `grantMessaging` on first approval. Revoke deletes the
    /// row, so the grant dies with the connection — per the SWIP's
    /// revocation rule.
    func hasMessagingGrant(_ origin: String) -> Bool {
        fetch(origin: origin)?.messagingGrantedAt != nil
    }

    /// No-op without a connection row — messaging requires the base
    /// connection grant first (`swarm_requestAccess`).
    func grantMessaging(origin: String, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.messagingGrantedAt == nil else { return }
        permission.messagingGrantedAt = .now
        save()
        notify(origin: origin, projection: "messagingGrant", source: source)
    }

    /// Drops the messaging tier (and its auto-approve) but keeps the
    /// connection — a manifest that stops declaring `messaging`
    /// withdraws only what it granted.
    func revokeMessaging(origin: String, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.messagingGrantedAt != nil else { return }
        permission.messagingGrantedAt = nil
        permission.autoApproveMessaging = false
        save()
        // SWIP messaging §"Revocation": the origin's subscriptions go too.
        NotificationCenter.default.post(name: .swarmMessagingRevoked, object: nil, userInfo: ["origin": origin])
        notify(origin: origin, projection: "messagingGrant", source: source)
    }

    /// Mirrors `isAutoApprovePublish` for the per-send messaging
    /// consent (`swarm_sendPss` / `swarm_sendGsoc`). Subscribe /
    /// identity never re-prompt once the tier grant exists.
    func isAutoApproveMessaging(origin: String) -> Bool {
        fetch(origin: origin)?.autoApproveMessaging ?? false
    }

    func setAutoApproveMessaging(origin: String, enabled: Bool, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.autoApproveMessaging != enabled else { return }
        permission.autoApproveMessaging = enabled
        save()
        notify(origin: origin, projection: "autoApprove.messaging", source: source)
    }

    // MARK: - Storage tier (SWIP storage extension)

    func hasStorageGrant(_ origin: String) -> Bool {
        fetch(origin: origin)?.storageGrantedAt != nil
    }

    /// No-op without a connection row: the storage tier sits on top of
    /// the connection.
    func grantStorage(origin: String, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.storageGrantedAt == nil else { return }
        permission.storageGrantedAt = .now
        save()
        notify(origin: origin, projection: "storageGrant", source: source)
    }

    /// Drops the storage tier and its auto-approve, keeping the
    /// connection. The batches the origin added stay with the node and
    /// stay claimed by it (`SwarmStorageClaimStore`); they are only no
    /// longer reported to it.
    func revokeStorage(origin: String, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.storageGrantedAt != nil || permission.autoApproveStorage else { return }
        permission.storageGrantedAt = nil
        permission.autoApproveStorage = false
        save()
        notify(origin: origin, projection: "storageGrant", source: source)
    }

    func isAutoApproveStorage(origin: String) -> Bool {
        fetch(origin: origin)?.autoApproveStorage ?? false
    }

    func setAutoApproveStorage(origin: String, enabled: Bool, source: SwarmMutationSource = .user) {
        guard let permission = fetch(origin: origin) else { return }
        guard permission.autoApproveStorage != enabled else { return }
        permission.autoApproveStorage = enabled
        save()
        notify(origin: origin, projection: "autoApprove.storage", source: source)
    }

    private func notify(origin: String, projection: String, source: SwarmMutationSource) {
        guard source == .user else { return }
        onUserMutation?(origin, projection)
    }

    private func fetch(origin: String) -> SwarmPermission? {
        let descriptor = FetchDescriptor<SwarmPermission>(
            predicate: #Predicate { $0.origin == origin }
        )
        return try? context.fetch(descriptor).first
    }

    private func save() {
        context.saveLogging("SwarmPermission", to: log)
        revision &+= 1
    }
}
