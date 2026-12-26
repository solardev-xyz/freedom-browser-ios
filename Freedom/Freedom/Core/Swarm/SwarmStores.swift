import CoreKit
import Foundation

/// The engine's own words for what one of its Swarm stores refused.
nonisolated struct SwarmStoreError: LocalizedError, Decodable, Equatable {
    let message: String
    /// `identity_taken`, `store_full`, …
    let code: String?

    var errorDescription: String? { message }
}

/// What the engine keeps about Swarm: each site's identities, its manifest,
/// and what was uploaded (freedom-core's design 0015, "Methods main calls").
@MainActor
struct SwarmStores {
    let runtime: CoreRuntime

    func ask<Answer: Decodable>(
        _ store: String, _ op: String, _ members: [String: TypedValue] = [:], as caller: CoreCaller = .shell,
        of parent: (parents: SwarmParents, parent: SwarmParent)? = nil
    ) async throws -> Answer {
        let params = JSONValue.object(members.mapValues(\.json).merging(["op": .string(op)]) { $1 })
        let session = try await runtime.run().session
        let ask = { (begun: (@Sendable (UInt64) -> Void)?) async throws -> Answered in
            try await session.request("swarm.\(store)", params, as: caller, deadline: .session(300_000), begun: begun)
        }
        let answered = if let (parents, parent) = parent { try await parents.with(parent, ask) } else { try await ask(nil) }
        return try answered.value()
    }

    nonisolated struct Answered: Decodable, Sendable {
        let result_typed, error_typed: TypedValue?

        func value<Value: Decodable>(as _: Value.Type = Value.self) throws -> Value {
            if let error_typed { throw try error_typed.decoded(as: SwarmStoreError.self) }
            return try (result_typed ?? .undefined).decoded()
        }
    }

    // MARK: - Who a site publishes as

    /// The identities a site has, as a question about them shows them.
    func identities(of key: String) async throws -> SwarmIdentities {
        try await ask("identities", "getOriginIdentityStateWithOwners", ["key": .init(key)])
    }

    /// The one it would get if the user wants a new one.
    func newIdentity(for key: String) async throws -> SwarmIdentity {
        try await ask("identities", "previewAppScopedIdentity", ["key": .init(key)])
    }

    func mayWriteFeeds(_ key: String) async throws -> Bool {
        try await ask("identities", "hasFeedGrant", ["key": .init(key)])
    }

    /// Who signs what the site writes to its feed `name`, or nil if it has none
    /// of that name. A feed keeps the identity it was made with.
    func signer(ofFeed name: String, of key: String) async throws -> FeedSigner? {
        try await ask("identities", "getFeedSigningIdentity", ["key": .init(key), "name": .init(name)])
    }

    /// Lets the site write as `identity`: the one it was shown, or none
    /// (`identity_taken`).
    func letWriteFeeds(_ key: String, as identity: SwarmIdentity, isNew: Bool) async throws {
        let site = TypedValue(key), activate = TypedValue(["activate": .init(true)])
        let _: Ignored = if identity.isOfNode {
            try await ask("identities", "ensureAntWalletIdentity", ["key": site, "options": activate])
        } else if isNew, let index = identity.siteKey?.index {
            try await ask(
                "identities", "createAppScopedIdentityAt", ["key": site, "index": .init(index), "options": activate]
            )
        } else {
            try await ask("identities", "activateIdentity", ["key": site, "identity_id": .init(identity.id)])
        }
        try await letWriteFeeds(key)
    }

    /// As whoever it is.
    func letWriteFeeds(_ key: String) async throws {
        let site = TypedValue(key)
        let _: Ignored = try await ask("identities", "assertFeedGrantable", ["key": site])
        guard try await !mayWriteFeeds(key) else { return }
        let _: Ignored = try await ask("identities", "grantFeedAccess", ["key": site])
    }

    // MARK: - A site's manifest

    /// What came of looking for one, and maybe what to ask the user.
    func checkManifest(
        of key: String, at url: URL, isConnecting: Bool, as parent: SwarmParent, in parents: SwarmParents
    ) async throws -> ManifestCheck {
        try await ask(
            "manifest", "check",
            ["key": .init(key), "url": .init(url.absoluteString), "eager": .init(isConnecting)], of: (parents, parent)
        )
    }

    /// Whether the site may go on.
    func decideManifest(of key: String, _ token: String, _ outcome: String) async throws -> Bool {
        let decided: Decided = try await ask(
            "manifest", "decide",
            ["key": .init(key), "token": .init(token), "outcome": .init(outcome), "live": .init(true)]
        )
        return decided.allowed == true
    }

    func releaseManifest(_ token: String) async throws {
        let _: Ignored = try await ask("manifest", "release", ["token": .init(token)])
    }

    nonisolated private struct Decided: Decodable { let allowed: Bool? }

    func manifest(of key: String) async throws -> SiteManifest? {
        try await ask("manifest", "get", ["origin": .init(key)])
    }

    func askEachTime(for capability: String, of key: String) async throws {
        let _: Ignored = try await ask(
            "manifest", "use-individual", ["origin": .init(key), "capability": .init(capability)]
        )
    }
}

/// An answer nobody reads.
nonisolated struct Ignored: Decodable {
    init(from _: Decoder) {}
}

nonisolated struct ManifestCheck: Decodable, Sendable {
    let kind: String
    let token: String?
    let model: ManifestView?
}

/// Who a site publishes as.
nonisolated struct SwarmIdentity: Decodable, Equatable, Identifiable, Sendable {
    struct SiteKey: Decodable, Equatable, Sendable { let index: Int }

    let id: String
    let mode: String
    let label: String?
    /// Nil while the wallet is locked.
    let owner: String?
    let siteKey: SiteKey?
    /// Other sites have it too.
    let shared: Bool?
    /// Nothing can be signed with it any more.
    let unavailable: Bool?

    /// The Swarm node's own wallet.
    var isOfNode: Bool { mode == "bee-wallet" }
}

/// Who signs what is written to a feed.
nonisolated struct FeedSigner: Decodable, Equatable, Sendable {
    let identityId: String?
    /// Nil if nothing can be signed with it.
    let owner: String?
    /// Whose feed it is. It can be another wallet's.
    let storedOwner: String?

    /// The feed's owner, if it is the one who signs.
    var publisher: String? {
        guard let owner, storedOwner == nil || storedOwner?.lowercased() == owner.lowercased() else { return nil }
        return owner
    }
}

nonisolated struct SwarmIdentities: Decodable, Equatable, Sendable {
    let identities: [SwarmIdentity]
    let activeIdentityId: String?
}
