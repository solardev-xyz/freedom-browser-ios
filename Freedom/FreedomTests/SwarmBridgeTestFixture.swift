import SwiftData
import XCTest
@testable import Freedom

@MainActor
final class RecordingBridgeReplies: SwarmBridgeReplies {
    private(set) var results: [(id: Int, value: Any)] = []
    private(set) var errors: [(id: Int, dict: [String: Any])] = []
    private(set) var events: [(name: String, data: Any)] = []

    func reply(id: Int, result: Any) { results.append((id, result)) }
    func reply(id: Int, errorObject: [String: Any]) { errors.append((id, errorObject)) }
    func emit(event: String, data: Any) { events.append((event, data)) }

    /// Clears what was recorded, for a test that dispatches several cases.
    func reset() {
        results.removeAll()
        errors.removeAll()
        events.removeAll()
    }
}

@MainActor
final class StubBridgeHost: SwarmBridgeHost {
    var displayURL: URL?
    var listener: OriginIdentity? { OriginIdentity.from(displayURL: displayURL) }
    var pendingSwarmApproval: ApprovalRequest? {
        didSet {
            if let request = pendingSwarmApproval {
                onParked?(request)
            }
        }
    }
    var onParked: ((ApprovalRequest) -> Void)?
}

/// Mutable state the SwarmServices / SwarmRouter closures read live.
/// Lives on a separate reference type so the closures can capture this
/// without reaching back through `self` during fixture init (which trips
/// Swift's definite-init analysis).
@MainActor
final class SwarmBridgeStubs {
    var stamps: [PostageBatch] = []
    var nodeReason: String?
    /// What `SwarmServices.nodePhase` reports; flip it to exercise the
    /// bridge's hold for a node that is coming up.
    var nodePhase: SwarmNodePhase = .ready
    /// Sockets opened with `history: true` (the mailbox).
    var historySubscriptions = 0
    /// Applied to each new subscription handle before it establishes.
    var configureSubscriptionHandle: ((StubSubscriptionHandle) -> Void)?
    var routerNodeReason: String?

    var createFeedManifest: SwarmFeedService.CreateManifest?
    var nextWriteIndex: SwarmFeedService.NextWriteIndex?
    var uploadSOC: SwarmFeedService.UploadSOC?
    var uploadBytes: SwarmFeedService.UploadBytes?
    var getChunk: SwarmFeedService.GetChunk?
    var publishUpload: SwarmPublishService.Upload?
    var getTag: ((Int) async throws -> BeeAPIClient.TagResponse)?
    var routerReadFeed: ((String, String, UInt64?) async throws -> SwarmRouter.FeedRead)?
    var uploadChunk: SwarmChunkService.UploadChunk?
    var chunkUploadSOC: SwarmFeedService.UploadSOC?
    var routerReadChunkRaw: ((String) async throws -> Data)?

    /// Tuple stand-in for `(decision, optional side-effect)` so the
    /// fixture can model the production "sheet writes a row before
    /// resolving" contract (see `setNextDecision(_:sideEffect:)`).
    struct QueuedDecision {
        let decision: ApprovalRequest.Decision
        let sideEffect: (@MainActor (ApprovalRequest) -> Void)?
    }

    var pendingDecisions: [QueuedDecision] = []

    /// Manifest discovery for `bzz://` origins; `nil` answers `.absent`.
    var discoverManifest: ((URL) async -> SwarmManifestDiscovery)?

    // Messaging extension stubs.
    var sendPss: SwarmMessagingService.SendPss?
    var getAddresses: SwarmMessagingService.GetAddresses?
    /// In-memory pipelines the registry "dialed", keyed `kind:key` —
    /// tests push payloads through these to emulate lurker delivery.
    var subscriptionHandles: [String: StubSubscriptionHandle] = [:]
    /// Emulates the node-wide lurker pool: when set, dialing more than
    /// this many concurrent pipelines fails like a WS close 1013.
    var nodePipelineCapacity: Int?

    // Storage extension stubs. The node stamps with the test vault's
    // node wallet (hardhat account #1) unless a test says otherwise.
    var storageNodeAddress: String? = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
    var storageHealth: [String: Any] = ["status": "ok", "walletScan": ["state": "done"]]
    var storageStamps: [[String: Any]] = []
    /// `eth_call` data → (result hex, verified).
    var storageChain: [String: (String, Bool)] = [:]
    var storageChainCalls = 0
    var storageConnect: SwarmStorage.ConnectAnswer = .adopted
    var storageConnects: [(batchId: String, relay: String?)] = []
}

/// Controllable in-memory `SwarmSubscriptionHandle` — the fixture's
/// stand-in for a gateway WebSocket.
@MainActor
final class StubSubscriptionHandle: SwarmSubscriptionHandle {
    var onMessage: (@MainActor (Data) -> Void)?
    var establishError: SwarmSubscriptionError?
    /// Delivered while establishing — how Ant sends a mailbox backlog.
    var deliverWhileEstablishing: [Data] = []
    /// Lets a test act while the pipeline is still establishing.
    var whileEstablishing: (@MainActor () async -> Void)?
    private(set) var cancelled = false

    nonisolated deinit {}

    func establish() async throws {
        for payload in deliverWhileEstablishing { onMessage?(payload) }
        await whileEstablishing?()
        if let establishError { throw establishError }
    }

    func cancel() { cancelled = true }

    func push(_ data: Data) { onMessage?(data) }
}

/// Drives `SwarmBridge.dispatch(...)` end-to-end without WebKit. Real
/// stores (`SwarmPermissionStore`, `SwarmFeedStore`, `TagOwnership`,
/// `SwarmFeedWriteLock`); closure-stubbed `SwarmFeedService` /
/// `SwarmPublishService`; deterministic `Vault` from a fixed test
/// mnemonic.
///
/// Approval flow: tests queue decisions via `setNextDecision(_:)`; the
/// fixture's `onParked` callback resolves the `ApprovalRequest` on a
/// `Task` hop so the bridge has time to suspend on the continuation.
@MainActor
final class SwarmBridgeTestFixture {
    let container: ModelContainer
    let permissionStore: SwarmPermissionStore
    let feedStore: SwarmFeedStore
    let manifestStore: SwarmManifestStore
    let publishHistoryStore: SwarmPublishHistoryStore
    let tagOwnership: TagOwnership
    let feedWriteLock: SwarmFeedWriteLock
    let vault: Vault
    let storageClaims: SwarmStorageClaimStore
    private let vaultService: String

    let host: StubBridgeHost
    let recorder: RecordingBridgeReplies
    let stubs: SwarmBridgeStubs
    let subscriptionRegistry: SwarmSubscriptionRegistry
    let services: SwarmServices
    let bridge: SwarmBridge

    init() async throws {
        let vaultService = "com.freedom.swarm.bridge.test.\(UUID().uuidString)"
        self.vaultService = vaultService
        let crypto = VaultCrypto(service: vaultService, preferred: .deviceBound)
        let vault = Vault(crypto: crypto)
        try await vault.create(mnemonic: try Mnemonic(phrase: hardhatMnemonic))
        self.vault = vault

        let container = try inMemoryContainer(
            for: SwarmPermission.self,
            SwarmFeedRecord.self,
            SwarmFeedIdentity.self,
            SwarmPublishHistoryRecord.self,
            DappPermission.self
        )
        self.container = container
        let permissionStore = SwarmPermissionStore(context: container.mainContext)
        let feedStore = SwarmFeedStore(context: container.mainContext)
        let publishHistoryStore = SwarmPublishHistoryStore(context: container.mainContext)
        self.permissionStore = permissionStore
        self.feedStore = feedStore
        self.publishHistoryStore = publishHistoryStore
        self.tagOwnership = TagOwnership()
        self.feedWriteLock = SwarmFeedWriteLock()

        let host = StubBridgeHost()
        let recorder = RecordingBridgeReplies()
        let stubs = SwarmBridgeStubs()
        self.host = host
        self.recorder = recorder
        self.stubs = stubs

        let manifestStore = SwarmManifestStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("manifests-\(UUID().uuidString).json"),
            permissionStore: permissionStore,
            feedStore: feedStore,
            discover: { [stubs] url in await stubs.discoverManifest?(url) ?? .absent }
        )
        self.manifestStore = manifestStore

        // In-memory subscription pipelines: each dial hands the test a
        // pushable handle; `nodePipelineCapacity` emulates the node's
        // lurker pool refusing with close 1013.
        let subscriptionRegistry = SwarmSubscriptionRegistry(
            connect: { [stubs] kind, key, history in
                let handle = StubSubscriptionHandle()
                stubs.configureSubscriptionHandle?(handle)
                if let cap = stubs.nodePipelineCapacity,
                   stubs.subscriptionHandles.values.filter({ !$0.cancelled }).count >= cap {
                    handle.establishError = .nodeSubscriptionLimit
                }
                stubs.subscriptionHandles["\(kind):\(key)"] = handle
                if history { stubs.historySubscriptions += 1 }
                return handle
            }
        )
        self.subscriptionRegistry = subscriptionRegistry

        let chunkService = SwarmChunkService(
            uploadChunk: { [stubs] body, batch in
                guard let stub = stubs.uploadChunk else {
                    XCTFail("uploadChunk unexpectedly called")
                    return (reference: "", tagUid: nil)
                }
                return try await stub(body, batch)
            },
            uploadSOC: { [stubs] o, id, s, body, b in
                guard let stub = stubs.chunkUploadSOC else {
                    XCTFail("chunk uploadSOC unexpectedly called")
                    return (reference: "", tagUid: nil)
                }
                return try await stub(o, id, s, body, b)
            }
        )

        let storageClaims = SwarmStorageClaimStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("swarm-storage-claims-test-\(UUID().uuidString).json")
        )
        self.storageClaims = storageClaims
        let services = SwarmServices(
            permissionStore: permissionStore,
            feedStore: feedStore,
            manifestStore: manifestStore,
            publishHistoryStore: publishHistoryStore,
            bee: BeeAPIClient(),
            publishService: SwarmPublishService(upload: { [stubs] path, body, ct, h, q in
                guard let stub = stubs.publishUpload else {
                    XCTFail("publishUpload unexpectedly called")
                    return (Data(), [:])
                }
                return try await stub(path, body, ct, h, q)
            }),
            feedService: SwarmFeedService(
                createFeedManifest: { [stubs] o, t, b in
                    guard let stub = stubs.createFeedManifest else {
                        XCTFail("createFeedManifest unexpectedly called")
                        return ""
                    }
                    return try await stub(o, t, b)
                },
                nextWriteIndex: { [stubs] o, t in
                    guard let stub = stubs.nextWriteIndex else {
                        XCTFail("nextWriteIndex unexpectedly called")
                        return 0
                    }
                    return try await stub(o, t)
                },
                uploadSOC: { [stubs] o, id, s, body, b in
                    guard let stub = stubs.uploadSOC else {
                        XCTFail("uploadSOC unexpectedly called")
                        return (reference: "", tagUid: nil)
                    }
                    return try await stub(o, id, s, body, b)
                },
                uploadBytes: { [stubs] payload, batch in
                    guard let stub = stubs.uploadBytes else {
                        XCTFail("uploadBytes unexpectedly called")
                        return ""
                    }
                    return try await stub(payload, batch)
                },
                getChunk: { [stubs] ref in
                    guard let stub = stubs.getChunk else {
                        XCTFail("getChunk unexpectedly called")
                        return Data()
                    }
                    return try await stub(ref)
                }
            ),
            chunkService: chunkService,
            readBudget: SwarmReadBudget(),
            messagingService: SwarmMessagingService(
                sendPss: { [stubs] topicHex, targets, recipient, body, batch in
                    guard let stub = stubs.sendPss else {
                        XCTFail("sendPss unexpectedly called")
                        return
                    }
                    try await stub(topicHex, targets, recipient, body, batch)
                },
                getAddresses: { [stubs] in
                    guard let stub = stubs.getAddresses else {
                        XCTFail("getAddresses unexpectedly called")
                        return (pssPublicKey: "", overlay: "")
                    }
                    return try await stub()
                },
                chunkService: chunkService
            ),
            subscriptionRegistry: subscriptionRegistry,
            vault: vault,
            tagOwnership: tagOwnership,
            feedWriteLock: feedWriteLock,
            nodeFailureReason: { [stubs] in stubs.nodeReason },
            currentStamps: { [stubs] in stubs.stamps },
            getTag: { [stubs] uid in
                guard let stub = stubs.getTag else {
                    XCTFail("getTag unexpectedly called")
                    return BeeAPIClient.TagResponse(
                        uid: 0, split: 0, seen: 0, stored: 0, sent: 0, synced: 0
                    )
                }
                return try await stub(uid)
            },
            nodePhase: { [stubs] in stubs.nodePhase },
            nodeHoldTimeout: 0.6,
            storage: SwarmStorageService(
                nodeAddress: { [stubs] in
                    guard let address = stubs.storageNodeAddress else { throw BeeAPIClient.Error.notRunning }
                    return address
                },
                health: { [stubs] in stubs.storageHealth },
                stamps: { [stubs] in stubs.storageStamps },
                connect: { [stubs] batchId, relay in
                    stubs.storageConnects.append((batchId, relay))
                    return stubs.storageConnect
                },
                postageCall: { [stubs] data in
                    stubs.storageChainCalls += 1
                    guard let answer = stubs.storageChain[data] else { throw BeeAPIClient.Error.timedOut }
                    return answer
                },
                ownerKey: { [vault] in
                    guard vault.state == .unlocked, let key = try? vault.signingKey(at: .beeWallet),
                          let address = try? key.ethereumAddress else { return nil }
                    return (address, key.privateKey)
                }
            ),
            storageClaims: storageClaims
        )
        self.services = services

        let router = SwarmRouter(
            isConnected: { [permissionStore] in permissionStore.isConnected($0) },
            listFeedsForOrigin: { [feedStore] in
                feedStore.all(forOrigin: $0).map(\.asListFeedsRow)
            },
            nodeFailureReason: { [stubs] in stubs.routerNodeReason },
            feedOwner: { [feedStore] origin, name in
                feedStore.lookup(origin: origin, name: name)?.owner
            },
            readFeed: { [stubs] o, t, i in
                guard let stub = stubs.routerReadFeed else {
                    throw SwarmRouter.FeedReadError.notFound
                }
                return try await stub(o, t, i)
            },
            readChunkRaw: { [stubs] address in
                guard let stub = stubs.routerReadChunkRaw else {
                    throw SwarmRouter.ChunkReadError.notFound
                }
                return try await stub(address)
            },
            readBudget: SwarmReadBudget()
        )

        self.bridge = SwarmBridge(
            host: host, router: router, services: services, replies: recorder
        )

        // Task-hop the resolve so the bridge can suspend on the
        // continuation before we resume it — `parkAndAwait` is mid-
        // `withCheckedContinuation` when `pendingSwarmApproval` is set.
        host.onParked = { [stubs] request in
            let queued: SwarmBridgeStubs.QueuedDecision
            if stubs.pendingDecisions.isEmpty {
                XCTFail("approval parked but no decision queued for \(request.kind)")
                queued = .init(decision: .denied, sideEffect: nil)
            } else {
                queued = stubs.pendingDecisions.removeFirst()
            }
            Task { @MainActor in
                queued.sideEffect?(request)
                request.decide(queued.decision)
            }
        }
    }

    /// Drains the test's Keychain namespace. Tests must call from
    /// `tearDown()` — `VaultCrypto.wipe()` is `@MainActor`, so deinit
    /// can't reach it.
    func tearDownAsync() async throws {
        try VaultCrypto(service: vaultService).wipe()
    }

    /// Decisions resolve in FIFO order — one per park. Tests queue
    /// before calling a handler that would park. `sideEffect` runs
    /// immediately before `request.decide(decision)` and models the
    /// production "sheet writes a row before resolving" contract
    /// (e.g. `SwarmFeedAccessSheet` setting `SwarmFeedIdentity` on
    /// approve).
    func setNextDecision(
        _ decision: ApprovalRequest.Decision,
        sideEffect: (@MainActor (ApprovalRequest) -> Void)? = nil
    ) {
        stubs.pendingDecisions.append(.init(decision: decision, sideEffect: sideEffect))
    }

    func dispatch(
        method: String,
        params: [String: Any] = [:],
        origin: OriginIdentity?,
        id: Int = 1
    ) async {
        await bridge.dispatch(id: id, method: method, params: params, origin: origin)
    }
}
