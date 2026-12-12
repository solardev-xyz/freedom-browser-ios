import Foundation

/// Bundle of swarm collaborators threaded `FreedomApp → TabStore →
/// BrowserTab → SwarmBridge`. Mirrors `WalletServices`'s shape —
/// adding a new collaborator is a one-field addition here instead of
/// an N-place plumbing change.
@MainActor
struct SwarmServices {
    let permissionStore: SwarmPermissionStore
    let feedStore: SwarmFeedStore
    /// bzz-hosted permission manifests: discovery, consent tokens and
    /// the projection of a batch decision onto the two stores above.
    let manifestStore: SwarmManifestStore
    /// Append-only log of every `window.swarm` publish/feed-write so the
    /// user can later browse what they uploaded and copy references back
    /// out. Bridge handlers do a two-step write (record on entry,
    /// complete/fail on bee response) — see `SwarmPublishHistoryStore`.
    let publishHistoryStore: SwarmPublishHistoryStore
    let bee: BeeAPIClient
    let publishService: SwarmPublishService
    let feedService: SwarmFeedService
    /// SWIP chunk-tier writes (`swarm_publishChunk`,
    /// `swarm_writeSingleOwnerChunk`). Reads bypass this — the router
    /// fetches raw bytes and validates via `SwarmChunkCodec`.
    let chunkService: SwarmChunkService
    /// Per-origin rate/bandwidth budget for permission-free reads.
    /// One instance per app session, shared across tabs so same-origin
    /// multi-tab reads draw from a single budget.
    let readBudget: SwarmReadBudget
    /// SWIP messaging extension: PSS/GSOC sends + messaging identity.
    let messagingService: SwarmMessagingService
    /// Subscription pipelines (`swarm_subscribe`). One per app session
    /// so the per-origin cap and the socket-per-key multiplexing hold
    /// across tabs.
    let subscriptionRegistry: SwarmSubscriptionRegistry
    /// Needed for HD-key derivation on feed-write paths — bridge
    /// resolves the publisher key via `SwarmFeedIdentity.signingKey(via:)`.
    let vault: Vault
    /// Tag ownership map for `swarm_getUploadStatus`'s cross-origin
    /// defense — bridge records the `(tagUid, origin)` after every
    /// successful publish, looks it up before forwarding the status
    /// query to bee. One instance per app session; shared across all
    /// `BrowserTab`s so cross-tab same-origin reads work.
    let tagOwnership: TagOwnership
    /// Shared across tabs so two-tab same-dapp updates serialize.
    let feedWriteLock: SwarmFeedWriteLock
    /// Returns `nil` when bee is fully ready, or one of
    /// `SwarmRouter.ErrorPayload.Reason`'s node-side strings otherwise.
    /// Composed once in `FreedomApp.init` from the four observable
    /// services (`SwarmNode`, `SettingsStore`, `BeeReadiness`,
    /// `StampService`); the closure reads them live, no caching, so a
    /// mode flip / sync-progress tick is reflected on the next
    /// `swarm_getCapabilities`.
    let nodeFailureReason: @MainActor () -> String?
    /// Live `[PostageBatch]` snapshot for `swarm_publishData` /
    /// `swarm_publishFiles` batch selection. Closure (rather than a
    /// `StampService` reference) keeps the bridge's surface narrow —
    /// it only needs to read stamps, not poll or buy them.
    let currentStamps: @MainActor () -> [PostageBatch]
    /// Tag-status fetch for `swarm_getUploadStatus`. Closure-extracted
    /// so unit tests can stub without `URLSession`/`URLProtocol`
    /// mocking — same pattern as `currentStamps` / `nodeFailureReason`.
    let getTag: @MainActor (Int) async throws -> BeeAPIClient.TagResponse
    /// Whether the node is up, coming up (starting, or restarted by the
    /// app), or off. Read live; calls wait while it is coming up.
    var nodePhase: @MainActor () -> SwarmNodePhase = { .ready }
    /// How long a page's call waits for a node that is coming up before it
    /// fails with `node-not-ready` (desktop waits 30 s as well).
    var nodeHoldTimeout: TimeInterval = 30
    /// SWIP storage extension. The defaults answer as a stopped node with
    /// no claims on disk, for tests that don't exercise storage.
    var storage = SwarmStorageService(
        nodeAddress: { throw BeeAPIClient.Error.notRunning },
        health: { throw BeeAPIClient.Error.notRunning },
        stamps: { throw BeeAPIClient.Error.notRunning },
        connect: { _, _ in .unreachable },
        postageCall: { _ in throw BeeAPIClient.Error.notRunning },
        ownerKey: { nil }
    )
    var storageClaims = SwarmStorageClaimStore(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("swarm-storage-claims-\(UUID().uuidString).json")
    )
    var storageAddQueue = SwarmStorageAddQueue()
}
