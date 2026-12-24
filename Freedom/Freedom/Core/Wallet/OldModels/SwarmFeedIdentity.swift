import Foundation
import SwiftData

/// User's choice of which key signs feeds for a given origin. Per
/// SWIP §8.6, immutable once set — flipping it would orphan existing
/// feeds (different signing key → different SOC ownership).
enum SwarmFeedIdentityMode: String, Codable {
    /// Per-origin publisher key under coin type 73406: the SWIP recipe
    /// (`recipeIndex`) for identities created since it, a counter path
    /// (`publisherKeyIndex`) for older ones. Never funded;
    /// cryptographically isolated from the user wallet.
    case appScoped = "app-scoped"
    /// Bee node's main wallet key (`m/44'/60'/0'/0/1`). Useful when a
    /// dapp needs feeds signed by a known funded identity.
    case beeWallet = "bee-wallet"
}

/// Of the app before the engine: only `OldStores` reads it, for the engine to
/// take over. A change of its properties would change the database.
///
/// Per-origin feed publisher identity. Lives separately from
/// `SwarmPermission` because SWIP §"Disconnection" requires feed
/// identity to survive revocation.
@Model
final class SwarmFeedIdentity {
    @Attribute(.unique) var origin: String
    var identityMode: SwarmFeedIdentityMode
    /// Allocated index for `appScoped` — feeds the BIP-32 derivation.
    /// `nil` for `beeWallet`.
    var publisherKeyIndex: Int?
    /// `n` of the SWIP's app-scoped key recipe (§"Deriving app-scoped
    /// keys"), derived from the origin's permission key: the same phrase
    /// gives the same owner on every conforming implementation. Set on
    /// app-scoped identities created since; older ones keep their
    /// `publisherKeyIndex`, because changing a key would change the owner
    /// of every feed it signed. Declaration default for SwiftData's
    /// lightweight migration.
    var recipeIndex: Int? = nil
    var grantedAt: Date

    init(
        origin: String,
        identityMode: SwarmFeedIdentityMode,
        publisherKeyIndex: Int? = nil,
        recipeIndex: Int? = nil,
        grantedAt: Date = .now
    ) {
        self.origin = origin
        self.identityMode = identityMode
        self.publisherKeyIndex = publisherKeyIndex
        self.recipeIndex = recipeIndex
        self.grantedAt = grantedAt
    }
}
