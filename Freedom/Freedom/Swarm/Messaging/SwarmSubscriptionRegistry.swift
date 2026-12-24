import Foundation

/// App-wide bookkeeping for `swarm_subscribe` pipelines — desktop's
/// `subscription-registry.js` ported to the bridge graph:
///
/// - **One pipeline per `(kind, key)`**: N live subscriptions to the same
///   GSOC address / PSS topic share one gateway WebSocket, fanned out to
///   every subscription's deliver closure. A `history` (mailbox)
///   subscription gets a socket of its own: Ant sends the recovered
///   backlog only to the socket that asked for it.
/// - **Establishing**: a subscription is registered before its pipeline is
///   up, so it counts toward the per-origin cap (SWIP: "Subscriptions
///   still being established count toward `maxSubscriptions`") and a
///   teardown meanwhile cancels it (`subscriptionCancelled`). One that
///   joins a pipeline still establishing waits for it. Messages arriving
///   meanwhile — a mailbox backlog arrives right away — are held (up to
///   `heldMessageLimit`) and handed to each waiting subscription before its
///   `subscribe` returns (SWIP: MUST NOT drop them).
/// - **Per-origin cap** (`SwarmCapabilities.Limits.maxSubscriptions`):
///   exceeding it throws `tooManySubscriptions` (-32602); the node's own
///   lurker-pool exhaustion arrives from the socket as
///   `nodeSubscriptionLimit` and maps to a retryable 4900.
/// - **Teardown**: per-owner (the page's document went away), per-origin
///   (connection or messaging grant revoked — observed here so revocation
///   works even with no bridge alive), and per-subscription
///   (`swarm_unsubscribe`).
/// - **No payload dedup**: the SWIP forbids suppressing a message because
///   its payload equals an earlier one's (a second "ok" is a message).
///
/// One instance per app session, injected via `SwarmServices`.
@MainActor
final class SwarmSubscriptionRegistry {
    typealias Connect = @MainActor (_ kind: String, _ key: String, _ history: Bool) -> any SwarmSubscriptionHandle

    enum RegistryError: Swift.Error, Equatable {
        case tooManySubscriptions(limit: Int)
        case nodeSubscriptionLimit
        /// Torn down (navigation, tab close, revoke) before it was established.
        case subscriptionCancelled
        case unreachable
    }

    /// How many messages a pipeline holds for subscriptions still waiting
    /// for it to establish (desktop's bound).
    static let heldMessageLimit = 256

    struct Subscription {
        let id: String
        let origin: String
        /// Identity of the hosting bridge/tab, or its document's number —
        /// teardown key for navigation and tab close.
        let owner: AnyHashable
        let kind: String
        let key: String
        let pipelineKey: String
        /// Emits the SWIP `message`-event payload into this
        /// subscription's page.
        let deliver: @MainActor ([String: Any]) -> Void
        /// False while its pipeline is still establishing.
        var active: Bool
    }

    private final class Pipeline {
        let handle: any SwarmSubscriptionHandle
        let kind: String
        let key: String
        /// Active subscriptions, fanned out to.
        var subscriptionIDs: Set<String> = []
        /// Subscriptions waiting for this pipeline to establish.
        var waiting: Set<String> = []
        /// Messages that arrived while anyone was waiting.
        var held: [Data] = []
        var establishing: Task<Void, Error>?

        init(handle: any SwarmSubscriptionHandle, kind: String, key: String) {
            self.handle = handle
            self.kind = kind
            self.key = key
        }

        // A page that is left lets go of it in one of WebKit's callbacks,
        // where an isolated deinit can crash.
        nonisolated deinit {}
    }

    private let connect: Connect
    private let maxSubscriptionsPerOrigin: Int
    private var subscriptions: [String: Subscription] = [:]
    private var pipelines: [String: Pipeline] = [:]
    private var observers: [any NSObjectProtocol] = []

    init(
        connect: @escaping Connect = { kind, key, history in
            SwarmSubscriptionSocket(kind: kind, key: key, history: history)
        },
        maxSubscriptionsPerOrigin: Int = SwarmCapabilities.Limits.defaults.maxSubscriptions
    ) {
        self.connect = connect
        self.maxSubscriptionsPerOrigin = maxSubscriptionsPerOrigin
        // SWIP §"Revocation": on disconnect, or when only the messaging
        // grant is revoked, the origin's subscriptions go.
        for name in [Notification.Name.swarmPermissionRevoked, .swarmMessagingRevoked] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] notification in
                guard let origin = notification.userInfo?["origin"] as? String else { return }
                MainActor.assumeIsolated { self?.cancelByOrigin(origin) }
            })
        }
    }

    /// Opens (or joins) the pipeline for `(kind, key)` and registers a
    /// subscription once it is established. Messages held for it while it
    /// waited are delivered before this returns.
    func subscribe(
        origin: String,
        owner: AnyHashable,
        kind: String,
        key: String,
        history: Bool = false,
        deliver: @escaping @MainActor ([String: Any]) -> Void
    ) async throws -> String {
        guard activeCount(origin: origin) < maxSubscriptionsPerOrigin else {
            throw RegistryError.tooManySubscriptions(limit: maxSubscriptionsPerOrigin)
        }
        let id = Self.makeSubscriptionID()
        let pipelineKey = history ? "\(kind):\(key):history:\(id)" : "\(kind):\(key)"
        subscriptions[id] = Subscription(
            id: id, origin: origin, owner: owner, kind: kind, key: key,
            pipelineKey: pipelineKey, deliver: deliver, active: false
        )

        let pipeline = pipelines[pipelineKey] ?? open(pipelineKey: pipelineKey, kind: kind, key: key, history: history)
        if let establishing = pipeline.establishing {
            pipeline.waiting.insert(id)
            do {
                try await establishing.value
            } catch {
                pipeline.waiting.remove(id)
                subscriptions.removeValue(forKey: id)
                drop(pipelineKey: pipelineKey, ifIs: pipeline)
                switch error {
                case SwarmSubscriptionError.nodeSubscriptionLimit:
                    throw RegistryError.nodeSubscriptionLimit
                default:
                    throw RegistryError.unreachable
                }
            }
            pipeline.establishing = nil
            pipeline.waiting.remove(id)
        }

        // Torn down while it waited (navigation, revoke).
        guard subscriptions[id] != nil, pipelines[pipelineKey] === pipeline else {
            subscriptions.removeValue(forKey: id)
            releaseIfUnused(pipelineKey: pipelineKey, pipeline: pipeline)
            throw RegistryError.subscriptionCancelled
        }
        subscriptions[id]?.active = true
        pipeline.subscriptionIDs.insert(id)
        let held = pipeline.held
        if pipeline.waiting.isEmpty { pipeline.held = [] }
        let receivedAt = Self.now()
        for payload in held {
            deliver(Self.message(subscriptionID: id, kind: kind, key: key, payload: payload, receivedAt: receivedAt))
        }
        return id
    }

    /// Origin-scoped close. `false` when nothing of `origin`'s had this id
    /// (the bridge answers the same either way: SWIP unsubscribe is
    /// idempotent and must not reveal other origins' ids).
    @discardableResult
    func unsubscribe(origin: String, id: String) -> Bool {
        guard let sub = subscriptions[id], sub.origin == origin else {
            return false
        }
        remove(sub)
        return true
    }

    /// Closes one: the engine's own, or if it is `owner`'s.
    func cancel(_ id: String, of owner: AnyHashable? = nil) {
        guard let sub = subscriptions[id], owner == nil || sub.owner == owner else { return }
        remove(sub)
    }

    /// The page's document went away — SWIP: subscriptions are
    /// page-scoped and MUST be torn down when it is unloaded or replaced.
    func cancelByOwner(_ owner: AnyHashable) {
        for sub in subscriptions.values where sub.owner == owner {
            remove(sub)
        }
    }

    /// Connection or messaging grant revoked — SWIP revocation rule.
    func cancelByOrigin(_ origin: String) {
        for sub in subscriptions.values where sub.origin == origin {
            remove(sub)
        }
    }

    /// Open and still-establishing subscriptions of `origin`.
    func activeCount(origin: String) -> Int {
        subscriptions.values.filter { $0.origin == origin }.count
    }

    // MARK: - Pipelines

    private func open(pipelineKey: String, kind: String, key: String, history: Bool) -> Pipeline {
        let handle = connect(kind, key, history)
        let pipeline = Pipeline(handle: handle, kind: kind, key: key)
        handle.onMessage = { [weak self, weak pipeline] payload in
            guard let self, let pipeline else { return }
            self.fanOut(pipeline: pipeline, payload: payload)
        }
        pipeline.establishing = Task { @MainActor in try await handle.establish() }
        pipelines[pipelineKey] = pipeline
        return pipeline
    }

    private func remove(_ sub: Subscription) {
        subscriptions.removeValue(forKey: sub.id)
        guard let pipeline = pipelines[sub.pipelineKey] else { return }
        pipeline.subscriptionIDs.remove(sub.id)
        // A subscription still waiting stays in `waiting` until its
        // subscribe wakes and finds itself gone.
        releaseIfUnused(pipelineKey: sub.pipelineKey, pipeline: pipeline)
    }

    private func releaseIfUnused(pipelineKey: String, pipeline: Pipeline) {
        guard pipeline.subscriptionIDs.isEmpty, pipeline.waiting.isEmpty else { return }
        drop(pipelineKey: pipelineKey, ifIs: pipeline)
    }

    private func drop(pipelineKey: String, ifIs pipeline: Pipeline) {
        guard pipelines[pipelineKey] === pipeline,
              pipeline.subscriptionIDs.isEmpty, pipeline.waiting.isEmpty else { return }
        pipeline.handle.cancel()
        pipelines.removeValue(forKey: pipelineKey)
    }

    private func fanOut(pipeline: Pipeline, payload: Data) {
        if !pipeline.waiting.isEmpty, pipeline.held.count < Self.heldMessageLimit {
            pipeline.held.append(payload)
        }
        let receivedAt = Self.now()
        for id in pipeline.subscriptionIDs {
            guard let sub = subscriptions[id], sub.active else { continue }
            sub.deliver(Self.message(
                subscriptionID: id, kind: pipeline.kind, key: pipeline.key,
                payload: payload, receivedAt: receivedAt
            ))
        }
    }

    /// SWIP messaging §"Events" — SubscriptionMessage.
    private static func message(
        subscriptionID: String, kind: String, key: String, payload: Data, receivedAt: Int
    ) -> [String: Any] {
        [
            "type": "swarm_subscription",
            "subscription": subscriptionID,
            "result": [
                "kind": kind,
                "key": key,
                "data": payload.base64EncodedString(),
                "encoding": "base64",
                "receivedAt": receivedAt,
            ],
        ]
    }

    private static func now() -> Int {
        Int(Date().timeIntervalSince1970 * 1000)
    }

    /// 32-hex opaque id, unique per session (desktop parity).
    private static func makeSubscriptionID() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}
