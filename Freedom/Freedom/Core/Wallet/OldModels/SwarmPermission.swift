import Foundation
import SwiftData

/// Of the app before the engine: only `OldStores` reads it, for the engine to
/// take over. A change of its properties would change the database.
///
/// One grant of dapp → swarm-publishing access, keyed by the normalized
/// `OriginIdentity.key`. Separate model from `DappPermission` because the
/// two surfaces sit at different trust tiers (wallet exposes account
/// signatures; swarm exposes node bandwidth + storage) and persist
/// independently. Feed identity (mode + per-origin publisher key index)
/// lives on `SwarmFeedIdentity` instead — that survives revocation; this
/// row doesn't.
@Model
final class SwarmPermission {
    @Attribute(.unique) var origin: String
    var connectedAt: Date
    var lastUsedAt: Date
    var autoApprovePublish: Bool
    var autoApproveFeeds: Bool
    /// Messaging tier (SWIP messaging extension). Declaration-level
    /// defaults (not just init defaults) so SwiftData's lightweight
    /// migration can fill existing rows.
    var autoApproveMessaging: Bool = false
    /// Set when the user approves the messaging-tier grant. `nil` =
    /// no grant. Lives on this row (not `SwarmFeedIdentity`) because
    /// the SWIP ties messaging to the connection lifecycle: revoke
    /// deletes the row and MUST drop the messaging grant with it.
    var messagingGrantedAt: Date?
    /// The feed grant (SWIP §"Permission Tiers"): what the feeds and
    /// signing tiers need on top of the connection. On this row, not on
    /// `SwarmFeedIdentity`, because disconnecting MUST revoke it while
    /// the identity itself survives. `nil` = no grant.
    var feedGrantedAt: Date? = nil
    /// Signing tier's own auto-approve (SOC writes, identity disclosure),
    /// separate from feeds since the SWIP split them: signing a SOC is a
    /// different act from writing a feed the app named.
    var autoApproveSigning: Bool = false
    /// The storage grant (SWIP storage extension §"Permission Model"):
    /// what `swarm_getStorageOwner`, `swarm_addBatch`,
    /// `swarm_getStorageStatus` and `swarm_signIn` need on top of the
    /// connection. On this row so a disconnect revokes it; the batches
    /// the origin added live in `SwarmStorageClaimStore` and outlast it.
    var storageGrantedAt: Date? = nil
    /// Storage auto-approve: re-adds of the origin's own batches and
    /// sign-ins skip the prompt. Never a batch's first add.
    var autoApproveStorage: Bool = false

    init(origin: String, connectedAt: Date = .now) {
        self.origin = origin
        self.connectedAt = connectedAt
        self.lastUsedAt = connectedAt
        self.autoApprovePublish = false
        self.autoApproveFeeds = false
        self.autoApproveMessaging = false
        self.messagingGrantedAt = nil
        self.feedGrantedAt = nil
        self.autoApproveSigning = false
        self.storageGrantedAt = nil
        self.autoApproveStorage = false
    }
}
