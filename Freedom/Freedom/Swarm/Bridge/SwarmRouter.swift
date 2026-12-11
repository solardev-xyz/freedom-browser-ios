import Foundation
import web3

/// Non-interactive method dispatch for `window.swarm`. Mirrors
/// `RPCRouter`'s shape: pure compute over injected dependencies,
/// returns a JSON-shaped `Any` for the bridge to pipe back to the
/// page, throws `RouterError` on any failure (the bridge maps to a
/// JSON-RPC error envelope).
///
/// Interactive methods — `swarm_requestAccess`, and at WP5/WP6 the
/// publish/feed-write methods — bypass the router and run in
/// `SwarmBridge` so they can park an approval continuation. Refused
/// methods (publish/feed at WP4, all unknowns) return `4200`.
@MainActor
final class SwarmRouter {
    enum RouterError: Swift.Error, Equatable {
        case unsupportedMethod(method: String)
        case invalidParams(reason: String?, message: String, details: ErrorDetails = .none)
        case nodeUnavailable(reason: String)
        case internalError(message: String)
    }

    /// SWIP §"Structured Error Reasons" extra `data` fields: `limit` /
    /// `actual`, `option`, `path`, and the read budget's `windowMs` /
    /// `maxRequests` / `maxBytes` / `retryAfterMs`.
    struct ErrorDetails: Equatable {
        enum Value: Equatable {
            case int(Int)
            case string(String)

            var json: Any {
                switch self {
                case .int(let value): value
                case .string(let value): value
                }
            }
        }

        var values: [String: Value] = [:]

        static let none = ErrorDetails()

        static func limit(_ limit: Int, actual: Int) -> ErrorDetails {
            ErrorDetails(values: ["limit": .int(limit), "actual": .int(actual)])
        }

        static func option(_ key: String) -> ErrorDetails {
            ErrorDetails(values: ["option": .string(key)])
        }

        static func path(_ path: String) -> ErrorDetails {
            ErrorDetails(values: ["path": .string(path)])
        }
    }

    /// Wire-format error envelope. `dataReason` populates JSON-RPC's
    /// `error.data.reason` for `4900` and `-32602` errors so dapps can
    /// branch on the structured reason without parsing `message`;
    /// `details` adds the reason's extra `data` fields.
    struct ErrorPayload: Equatable {
        let code: Int
        let message: String
        let dataReason: String?
        var details: ErrorDetails = .none

        /// The JSON-RPC `error` object. Every `-32602` carries a reason
        /// (SWIP: SHOULD), `invalid_params` when nothing more specific
        /// applies.
        var wireObject: [String: Any] {
            var object: [String: Any] = ["code": code, "message": message]
            let reason = dataReason ?? (code == Code.invalidParams ? Reason.invalidParams : nil)
            if reason != nil || !details.values.isEmpty {
                var data = details.values.mapValues(\.json)
                if let reason { data["reason"] = reason }
                object["data"] = data
            }
            return object
        }

        /// EIP-1193-aligned codes. Same numbers as `RPCRouter.ErrorPayload.Code`
        /// where they overlap, so a dapp wiring a single error handler can
        /// dispatch on `code` regardless of which provider threw.
        enum Code {
            static let userRejected = 4001         // SWIP §"4001"
            static let unauthorized = 4100         // SWIP §"4100"
            static let unsupportedMethod = 4200    // SWIP §"4200"
            static let nodeUnavailable = 4900      // SWIP §"4900"
            /// EIP-1474; not in the SWIP table but the wallet bridge
            /// returns it for the same condition (concurrent-approval
            /// contention) so a dapp's single error handler can match
            /// across both providers.
            static let resourceUnavailable = -32002
            static let invalidParams = -32602      // JSON-RPC 2.0
            static let internalError = -32603      // JSON-RPC 2.0
        }

        /// Vocabulary for `error.data.reason` and
        /// `swarm_getCapabilities.result.reason`. Single source of truth so
        /// the JS-side feature-detect on a `not-connected` capabilities
        /// reply reads the same string a JS-side error handler would see
        /// from a publish-in-ultralight-mode 4900.
        enum Reason {
            // capability reasons (also used as 4900 data.reason on
            // permission-gated calls in WP5/WP6)
            static let notConnected = "not-connected"
            static let nodeStopped = "node-stopped"
            static let nodeNotReady = "node-not-ready"
            static let noUsableStamps = "no-usable-stamps"
            /// `4100` reason (SWIP §"4100 reasons"). Underscored, unlike
            /// the capability reason `not-connected` above.
            static let notConnectedGrant = "not_connected"
            static let tagOwnershipMismatch = "tag_ownership_mismatch"
            /// `4100` for a page whose origin can't hold Swarm grants (no
            /// origin, or a scheme iOS doesn't grant). Desktop uses the
            /// same name for its sign-in refusal.
            static let unsupportedOrigin = "unsupported_origin"
            // -32602 reasons — full list per SWIP §"Structured Error Reasons"
            static let invalidParams = "invalid_params"
            static let missingContentType = "missing_content_type"
            static let emptyFiles = "empty_files"
            static let tooManyFiles = "too_many_files"
            static let invalidPath = "invalid_path"
            static let duplicatePath = "duplicate_path"
            static let invalidIndexDocument = "invalid_index_document"
            static let feedEmpty = "feed_empty"
            static let entryNotFound = "entry_not_found"
            static let feedNotFound = "feed_not_found"
            static let indexAlreadyExists = "index_already_exists"
            static let payloadTooLarge = "payload_too_large"
            static let invalidTopic = "invalid_topic"
            static let invalidOwner = "invalid_owner"
            static let invalidFeedName = "invalid_feed_name"
            // chunk-tier reasons (SWIP low-level chunk methods)
            static let invalidReference = "invalid_reference"
            static let invalidIdentifier = "invalid_identifier"
            static let invalidSpan = "invalid_span"
            static let chunkNotFound = "chunk_not_found"
            static let chunkTypeMismatch = "chunk_type_mismatch"
            static let unsupportedOption = "unsupported_option"
            static let rateLimited = "rate_limited"
            static let dataTooLarge = "data_too_large"
            // messaging-extension reasons (SWIP messaging §"Error Format")
            static let invalidKind = "invalid_kind"
            static let invalidAddress = "invalid_address"
            static let invalidRecipient = "invalid_recipient"
            static let invalidTarget = "invalid_target"
            static let invalidPayload = "invalid_payload"
            static let subscriptionNotFound = "subscription_not_found"
            static let tooManySubscriptions = "too_many_subscriptions"
            /// 4900 `data.reason` when the node-wide lurker pool is
            /// exhausted by other origins' subscriptions — retryable,
            /// deliberately distinct from `too_many_subscriptions`
            /// (same vocabulary as desktop).
            static let nodeSubscriptionLimit = "node_subscription_limit"
            /// 4900: torn down (navigation, tab close, revoke) before it
            /// was established.
            static let subscriptionCancelled = "subscription_cancelled"
            /// -32603: deriving a topic's GSOC signer failed.
            static let gsocMiningFailed = "gsoc_mining_failed"
            /// -32602 (encryption-key extension): a public key that isn't a
            /// point on secp256k1; `data.index` names the entry.
            static let invalidPublicKey = "invalid_public_key"
            // storage-extension reasons (SWIP storage §"swarm_addBatch")
            static let limitExceeded = "limit_exceeded"
            static let storageNotGranted = "storage_not_granted"
        }
    }

    /// Result shape passed back from the bee feed-read closure. Mirrors
    /// `BeeAPIClient.FeedReadResult` but kept router-local so the router
    /// has no transport dependency.
    struct FeedRead: Equatable {
        let payload: Data
        let index: UInt64
        let nextIndex: UInt64?
    }

    /// Sentinel errors the `readFeed` closure surfaces. The router
    /// translates them into SWIP wire reasons; transport / parse
    /// failures the closure can't classify propagate as `internalError`.
    enum FeedReadError: Swift.Error, Equatable {
        /// Bee returned 404 — `feed_empty` (no index) or `entry_not_found`
        /// (specific index) depending on the read shape.
        case notFound
        /// Bee's HTTP API isn't responding — `node-stopped`. Lets us skip
        /// a separate `/node` reachability probe (the actual `/feeds`
        /// call surfaces this directly) and dodges the probe-then-call
        /// race where state changes between the two.
        case unreachable
    }

    /// Sentinel errors the `readChunkRaw` closure surfaces — same
    /// contract as `FeedReadError`, chunk-tier vocabulary: 404 becomes
    /// `chunk_not_found`, connection failure becomes `4900
    /// node-stopped`, anything else propagates as `internalError`
    /// (SWIP: transient errors MUST NOT be misclassified as not-found).
    enum ChunkReadError: Swift.Error, Equatable {
        case notFound
        case unreachable
    }

    /// Hot-path connection check — `SwarmPermissionStore.isConnected` in
    /// production. Closure rather than a store reference so the router
    /// has read-only access to exactly what it needs (no `grant`/`revoke`
    /// surface) and tests can stub it without a SwiftData container.
    private let isConnected: @MainActor (String) -> Bool
    /// Caller-origin-scoped, already in `swarm_listFeeds` row shape.
    /// Production wiring maps `SwarmFeedStore.all(forOrigin:)` through
    /// `SwarmFeedRecord.asListFeedsRow`; tests inject pre-formed dicts
    /// directly so the router stays SwiftData-free.
    private let listFeedsForOrigin: @MainActor (String) -> [[String: Any]]
    /// Returns `nil` when bee is fully ready, or one of the node-side
    /// `Reason` strings otherwise. Production wiring composes from
    /// `SwarmNode.status`, `BeeReadiness.state`, and
    /// `StampService.hasUsableStamps`.
    private let nodeFailureReason: @MainActor () -> String?
    /// Stored owner address for `(origin, name)`, from the local feed
    /// store. Returns `nil` when no record exists — `swarm_readFeedEntry`
    /// translates that to `feed_not_found`.
    private let feedOwner: @MainActor (String, String) -> String?
    /// `(owner, topic, index?)` → bee `GET /feeds/{owner}/{topic}`.
    /// Throws `FeedReadError.notFound` for bee 404,
    /// `FeedReadError.unreachable` when bee's HTTP API can't be reached,
    /// anything else for transport / parse failures.
    private let readFeed: @MainActor (String, String, UInt64?) async throws -> FeedRead
    /// `(64-hex chunk address)` → bee `GET /chunks/{address}` raw
    /// bytes. Throws `ChunkReadError` sentinels analogous to `readFeed`.
    private let readChunkRaw: @MainActor (String) async throws -> Data
    /// `GET /bytes/{reference}`: the node joins a blob's chunk tree,
    /// verifying each chunk and recovering erasure-coded content. Throws
    /// `ChunkReadError` sentinels like `readChunkRaw`.
    private let readBytes: @MainActor (String) async throws -> Data
    /// Shared per-origin budget for the permission-free read methods.
    /// SWIP §"Permission-Free Reads" — rate limiting is a MUST.
    private let readBudget: SwarmReadBudget

    init(
        isConnected: @escaping @MainActor (String) -> Bool,
        listFeedsForOrigin: @escaping @MainActor (String) -> [[String: Any]],
        nodeFailureReason: @escaping @MainActor () -> String?,
        feedOwner: @escaping @MainActor (String, String) -> String?,
        readFeed: @escaping @MainActor (String, String, UInt64?) async throws -> FeedRead,
        readChunkRaw: @escaping @MainActor (String) async throws -> Data,
        readBytes: @escaping @MainActor (String) async throws -> Data = { _ in
            throw ChunkReadError.unreachable
        },
        readBudget: SwarmReadBudget
    ) {
        self.isConnected = isConnected
        self.listFeedsForOrigin = listFeedsForOrigin
        self.nodeFailureReason = nodeFailureReason
        self.feedOwner = feedOwner
        self.readFeed = readFeed
        self.readChunkRaw = readChunkRaw
        self.readBytes = readBytes
        self.readBudget = readBudget
    }

    func handle(method: String, params: [String: Any], origin: OriginIdentity) async throws -> Any {
        switch method {
        case "swarm_getCapabilities":
            return capabilities(origin: origin).asJSONDict
        case "swarm_listFeeds":
            try admitRead(origin: origin)
            return listFeeds(origin: origin)
        case "swarm_readFeedEntry":
            try admitRead(origin: origin)
            return try await readFeedEntry(params: params, origin: origin)
        case "swarm_readChunk":
            try admitRead(origin: origin)
            return try await readChunk(params: params, origin: origin)
        case "swarm_readData":
            try admitRead(origin: origin)
            return try await readData(params: params, origin: origin)
        case "swarm_readSingleOwnerChunk":
            try admitRead(origin: origin)
            return try await readSingleOwnerChunk(params: params, origin: origin)
        default:
            throw RouterError.unsupportedMethod(method: method)
        }
    }

    /// Budget gate for the four permission-free read methods. Throws
    /// the SWIP's `rate_limited` invalid-params error when the origin
    /// exceeded its window — an analytics-friendly reason code, not a
    /// condition the dapp should retry without backoff.
    private func admitRead(origin: OriginIdentity) throws {
        let connected = isConnected(origin.key)
        guard readBudget.admit(origin: origin.key, isConnected: connected) else {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.rateLimited,
                message: "Per-origin read budget exceeded — retry later.",
                details: readBudget.refusalDetails(origin: origin.key, isConnected: connected)
            )
        }
    }

    /// Surfaced for `SwarmBridge`'s pre-call gate on permission-required
    /// methods (WP5/WP6 publish + feed-write) — same vocabulary as
    /// `swarm_getCapabilities.reason` so dapps don't have to learn two.
    func capabilities(origin: OriginIdentity) -> SwarmCapabilities {
        if !isConnected(origin.key) {
            return .init(canPublish: false,
                         reason: ErrorPayload.Reason.notConnected,
                         limits: .defaults)
        }
        if let reason = nodeFailureReason() {
            return .init(canPublish: false, reason: reason, limits: .defaults)
        }
        return .init(canPublish: true, reason: nil, limits: .defaults)
    }

    /// Caller-origin-scoped — returns `[]` for any origin that has not
    /// created a feed under this app instance. SWIP §"Behavior" makes the
    /// scoping mandatory; cross-origin enumeration would leak feed
    /// existence to other dapps.
    func listFeeds(origin: OriginIdentity) -> [[String: Any]] {
        listFeedsForOrigin(origin.key)
    }

    /// SWIP §"swarm_readFeedEntry". No permission gate (feeds are public
    /// data; the same lookup is available from any bee gateway), the
    /// only pre-flight is HTTP reachability. Param shape:
    /// - exactly one of `topic` (raw 64-hex) or `name` (string for
    ///   `keccak256(origin + "/" + name)` derivation)
    /// - `owner` is required with `topic`; with `name` it falls back to
    ///   the local feed-store record, and is required if no record
    /// - optional `index` — non-negative integer
    func readFeedEntry(params: [String: Any], origin: OriginIdentity) async throws -> [String: Any] {
        // `as? String` collapses both "key absent" and "key present with
        // NSNull" to nil — exactly what we want; the dapp can't
        // distinguish those two on the JSON-RPC wire either.
        let topicString = params["topic"] as? String
        let nameString = params["name"] as? String
        if topicString != nil && nameString != nil {
            throw RouterError.invalidParams(
                reason: nil,
                message: "Provide either topic or name, not both."
            )
        }

        let resolvedIndex: UInt64?
        switch params["index"] {
        case nil, is NSNull:
            resolvedIndex = nil
        case let int as Int where int >= 0:
            resolvedIndex = UInt64(int)
        default:
            throw RouterError.invalidParams(
                reason: nil,
                message: "index must be a non-negative integer."
            )
        }

        let topicHex: String
        let ownerHex: String

        if let topic = topicString {
            guard SwarmRef.isHex(topic, length: 64) else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.invalidTopic,
                    message: "topic must be a 64-character hex string."
                )
            }
            topicHex = topic.lowercased()
            guard let owner = (params["owner"] as? String)
                .flatMap(Self.normalizeOwnerHex) else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.invalidOwner,
                    message: "owner is required when using topic."
                )
            }
            ownerHex = owner
        } else if let name = nameString {
            guard Self.isValidFeedName(name) else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.invalidFeedName,
                    message: "name must be 1-64 chars, no '/', no control chars."
                )
            }
            topicHex = FeedTopic.derive(origin: origin.key, name: name)
            if let providedOwner = params["owner"] as? String {
                guard let normalized = Self.normalizeOwnerHex(providedOwner) else {
                    throw RouterError.invalidParams(
                        reason: ErrorPayload.Reason.invalidOwner,
                        message: "owner must be a 40-character hex address."
                    )
                }
                ownerHex = normalized
            } else if let stored = feedOwner(origin.key, name).flatMap(Self.normalizeOwnerHex) {
                ownerHex = stored
            } else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.feedNotFound,
                    message: "Feed not found locally — pass owner explicitly."
                )
            }
        } else {
            throw RouterError.invalidParams(
                reason: nil,
                message: "Either topic or name is required."
            )
        }

        let result: FeedRead
        do {
            result = try await readFeed(ownerHex, topicHex, resolvedIndex)
        } catch FeedReadError.unreachable {
            throw RouterError.nodeUnavailable(reason: ErrorPayload.Reason.nodeStopped)
        } catch FeedReadError.notFound {
            if let index = resolvedIndex {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.entryNotFound,
                    message: "No entry at index \(index)."
                )
            }
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.feedEmpty,
                message: "Feed has no entries."
            )
        } catch {
            throw RouterError.internalError(message: "\(error)")
        }

        readBudget.recordBytes(origin: origin.key, bytes: result.payload.count)

        // A page reads indexes as JS numbers: past 2^53 − 1 one would round
        // to another entry's index (and `Int(_:)` would trap past Int.max).
        guard result.index <= Self.maxSafeInteger else {
            throw RouterError.internalError(
                message: "Feed index \(result.index) is past the largest index a page can read."
            )
        }
        // SWIP §"swarm_readFeedEntry" `nextIndex`: for a latest read the
        // next index as the node reports it; for an explicit read
        // `index + 1`, whether or not that slot is taken. `null` past
        // Number.MAX_SAFE_INTEGER — `NSNull` so the page gets a real
        // `null`, not `undefined`.
        let next = resolvedIndex == nil ? result.nextIndex : result.index + 1
        return [
            "data": result.payload.base64EncodedString(),
            "encoding": "base64",
            "index": Int(result.index),
            "nextIndex": next.flatMap { $0 <= Self.maxSafeInteger ? Int($0) as Any : nil } ?? NSNull(),
        ]
    }

    /// `Number.MAX_SAFE_INTEGER`, the largest index a page can hold exactly.
    static let maxSafeInteger: UInt64 = (1 << 53) - 1

    // MARK: - Chunk tier reads

    /// SWIP §"swarm_readChunk". Permission-free (same rationale as
    /// `swarm_readFeedEntry`), budget-gated, and type-validated: the
    /// returned bytes must BMT-hash back to the requested address or
    /// the read rejects with `chunk_type_mismatch`.
    func readChunk(params: [String: Any], origin: OriginIdentity) async throws -> [String: Any] {
        guard let reference = params["reference"] as? String,
              SwarmRef.isHex(reference, length: 64) else {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.invalidReference,
                message: "reference must be a 64-character hex string."
            )
        }
        try Self.requireEmptyOptions(params)

        let referenceHex = reference.lowercased()
        let raw = try await fetchChunk(
            addressHex: referenceHex,
            notFoundMessage: "No chunk at \(referenceHex)."
        )
        let parsed: (span: UInt64, payload: Data)
        do {
            parsed = try SwarmChunkCodec.parseCAC(referenceHex: referenceHex, raw: raw)
        } catch {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.chunkTypeMismatch,
                message: "Bytes at address don't validate as a content-addressed chunk."
            )
        }
        readBudget.recordBytes(origin: origin.key, bytes: parsed.payload.count)
        return [
            "data": parsed.payload.base64EncodedString(),
            "encoding": "base64",
            "span": SwarmChunkCodec.spanJSON(parsed.span),
        ]
    }

    /// SWIP §"swarm_readData": a whole blob by its root reference, joined
    /// by the node. The root is read and verified as a CAC first, and the
    /// blob's size taken from its span (redundancy byte cleared), so an
    /// oversized blob is refused before anything more is downloaded:
    /// `data_too_large` when it exceeds the origin's whole byte budget,
    /// `rate_limited` when it doesn't fit what is left of the window. The
    /// root counts against the budget either way. A blob held in its root
    /// chunk is that chunk's payload; a larger one has its remaining size
    /// reserved before the node joins it. (Desktop: `handleReadData`.)
    func readData(params: [String: Any], origin: OriginIdentity) async throws -> [String: Any] {
        // 32-byte references only: encrypted (64-byte) ones aren't
        // decrypted for pages (SWIP: MAY refuse with invalid_reference).
        guard let reference = params["reference"] as? String,
              SwarmRef.isHex(reference, length: 64) else {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.invalidReference,
                message: "reference must be a 64-character hex string."
            )
        }
        try Self.requireEmptyOptions(params)

        let referenceHex = reference.lowercased()
        let connected = isConnected(origin.key)
        let raw = try await fetchChunk(addressHex: referenceHex, notFoundMessage: "No data at \(referenceHex).")
        let root: (span: UInt64, payload: Data)
        do {
            root = try SwarmChunkCodec.parseCAC(referenceHex: referenceHex, raw: raw)
        } catch {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.chunkTypeMismatch,
                message: "The root doesn't validate as a content-addressed chunk."
            )
        }
        // The root came off the network: charged before any refusal.
        let rootFits = readBudget.charge(origin: origin.key, isConnected: connected, bytes: raw.count)

        let size = SwarmChunkCodec.dataSize(rawSpan: root.span)
        let maxBytes = readBudget.maxBytes(isConnected: connected)
        guard size <= UInt64(maxBytes) else {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.dataTooLarge,
                message: "Data exceeds the maximum read size of \(maxBytes) bytes.",
                details: .limit(maxBytes, actual: size <= Self.maxSafeInteger ? Int(size) : Int.max)
            )
        }
        guard rootFits else { throw rateLimited(origin: origin, connected: connected) }

        let data: Data
        if size <= UInt64(SwarmSOC.maxChunkPayloadSize) {
            guard UInt64(root.payload.count) >= size else {
                throw RouterError.internalError(
                    message: "Root chunk holds \(root.payload.count) bytes of a \(size)-byte blob."
                )
            }
            data = root.payload.prefix(Int(size))
        } else {
            let remaining = Int(size) - raw.count
            if remaining > 0,
               !readBudget.reserve(origin: origin.key, isConnected: connected, bytes: remaining) {
                throw rateLimited(origin: origin, connected: connected)
            }
            do {
                data = try await readBytes(referenceHex)
            } catch ChunkReadError.unreachable {
                throw RouterError.nodeUnavailable(reason: ErrorPayload.Reason.nodeStopped)
            } catch ChunkReadError.notFound {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.chunkNotFound,
                    message: "A chunk of \(referenceHex) is missing."
                )
            } catch {
                throw RouterError.internalError(message: "\(error)")
            }
            guard UInt64(data.count) == size else {
                throw RouterError.internalError(
                    message: "Node returned \(data.count) bytes for a \(size)-byte blob."
                )
            }
        }
        return ["data": data.base64EncodedString(), "encoding": "base64"]
    }

    private func rateLimited(origin: OriginIdentity, connected: Bool) -> RouterError {
        .invalidParams(
            reason: ErrorPayload.Reason.rateLimited,
            message: "Per-origin read budget exceeded — retry later.",
            details: readBudget.refusalDetails(origin: origin.key, isConnected: connected)
        )
    }

    /// SWIP §"swarm_readSingleOwnerChunk". Exactly one of `address` or
    /// the (`owner`, `identifier`) pair; when the pair is given the
    /// address is derived as `keccak256(identifier || owner)`. The
    /// returned bytes must parse as a SOC whose recovered owner
    /// re-derives the requested address (`chunk_type_mismatch`
    /// otherwise) — a CAC living at the same address is rejected here.
    func readSingleOwnerChunk(
        params: [String: Any], origin: OriginIdentity
    ) async throws -> [String: Any] {
        let addressParam = params["address"] as? String
        let ownerParam = params["owner"] as? String
        let identifierParam = params["identifier"] as? String

        let addressHex: String
        if let address = addressParam {
            guard ownerParam == nil, identifierParam == nil else {
                throw RouterError.invalidParams(
                    reason: nil,
                    message: "Provide either address or owner+identifier, not both."
                )
            }
            guard SwarmRef.isHex(address, length: 64) else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.invalidReference,
                    message: "address must be a 64-character hex string."
                )
            }
            addressHex = address.lowercased()
        } else {
            guard let owner = ownerParam.flatMap(Self.normalizeOwnerHex),
                  let ownerBytes = Data(hex: owner), ownerBytes.count == 20 else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.invalidOwner,
                    message: "owner is required (with identifier) when address is omitted."
                )
            }
            guard let identifier = identifierParam,
                  SwarmRef.isHex(identifier, length: 64),
                  let identifierBytes = Data(hex: identifier.lowercased()),
                  identifierBytes.count == 32 else {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.invalidIdentifier,
                    message: "identifier must be a 64-character hex string."
                )
            }
            addressHex = SwarmSOC.socAddress(
                identifier: identifierBytes, ownerAddress: ownerBytes
            ).web3.hexString.web3.noHexPrefix
        }
        try Self.requireEmptyOptions(params)

        let raw = try await fetchChunk(
            addressHex: addressHex,
            notFoundMessage: "No single-owner chunk at \(addressHex)."
        )
        let parsed: SwarmChunkCodec.SOCRead
        do {
            parsed = try SwarmChunkCodec.parseSOC(addressHex: addressHex, raw: raw)
        } catch {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.chunkTypeMismatch,
                message: "Bytes at address don't validate as a single-owner chunk."
            )
        }
        readBudget.recordBytes(origin: origin.key, bytes: parsed.payload.count)
        return [
            "data": parsed.payload.base64EncodedString(),
            "encoding": "base64",
            "span": SwarmChunkCodec.spanJSON(parsed.span),
            "reference": addressHex,
            "owner": parsed.owner,
            "identifier": parsed.identifierHex,
            "signature": parsed.signatureHex,
        ]
    }

    /// Shared `GET /chunks/{address}` with SWIP error translation.
    /// Pre-flight is the fetch itself — reads work regardless of node
    /// mode and consume no stamps, so mode/readiness/stamp checks MUST
    /// NOT apply here (same rule as `readFeedEntry`).
    private func fetchChunk(
        addressHex: String, notFoundMessage: String
    ) async throws -> Data {
        do {
            return try await readChunkRaw(addressHex)
        } catch ChunkReadError.unreachable {
            throw RouterError.nodeUnavailable(reason: ErrorPayload.Reason.nodeStopped)
        } catch ChunkReadError.notFound {
            throw RouterError.invalidParams(
                reason: ErrorPayload.Reason.chunkNotFound,
                message: notFoundMessage
            )
        } catch {
            throw RouterError.internalError(message: "\(error)")
        }
    }

    /// SWIP §"Options object" — the v1 chunk-method `options` surface
    /// is deliberately empty; any provided key MUST reject with
    /// `unsupported_option` so future additions degrade safely.
    /// Shared by the router reads and the bridge's chunk writes.
    static func requireEmptyOptions(_ params: [String: Any]) throws {
        switch params["options"] {
        case nil, is NSNull:
            return
        case let dict as [String: Any]:
            if let key = dict.keys.sorted().first {
                throw RouterError.invalidParams(
                    reason: ErrorPayload.Reason.unsupportedOption,
                    message: "Unsupported option: \(key)",
                    details: .option(key)
                )
            }
        default:
            throw RouterError.invalidParams(
                reason: nil,
                message: "options must be an object."
            )
        }
    }

    /// Returns lowercased 40-char hex, no `0x` prefix. `nil` for any
    /// input that doesn't match the canonical Ethereum-address shape.
    private static func normalizeOwnerHex(_ raw: String) -> String? {
        let prefixed = Hex.prefixed(raw)
        guard Hex.isAddressShape(prefixed) else { return nil }
        return Hex.stripped(prefixed).lowercased()
    }

    /// SWIP §"swarm_createFeed" name rules — 1-64 chars, no `/`, no
    /// control. Internal so `SwarmBridge.handleCreateFeed` shares the
    /// same check `readFeedEntry` does without duplicating it.
    /// SWIP §"swarm_createFeed": 1–64 UTF-16 code units (JavaScript
    /// `string.length`, as desktop counts), no `/`, no control characters.
    /// `count` would count grapheme clusters: a family emoji is one there
    /// but 11 code units in the page.
    static func isValidFeedName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf16.count <= 64, !name.contains("/") else { return false }
        return name.unicodeScalars.allSatisfy { $0.value >= 32 }
    }

    /// Map `RouterError` to the wire-format envelope. Bridge calls this
    /// after `handle` throws so the JSON reply always carries an
    /// EIP-1193-shaped error.
    func errorPayload(for error: Swift.Error) -> ErrorPayload {
        guard let routerError = error as? RouterError else {
            return ErrorPayload(code: ErrorPayload.Code.internalError,
                                message: "\(error)", dataReason: nil)
        }
        switch routerError {
        case .unsupportedMethod(let method):
            return ErrorPayload(code: ErrorPayload.Code.unsupportedMethod,
                                message: "Method not supported: \(method)",
                                dataReason: nil)
        case .invalidParams(let reason, let message, let details):
            return ErrorPayload(code: ErrorPayload.Code.invalidParams,
                                message: message, dataReason: reason, details: details)
        case .nodeUnavailable(let reason):
            return ErrorPayload(code: ErrorPayload.Code.nodeUnavailable,
                                message: "Node unavailable: \(reason)",
                                dataReason: reason)
        case .internalError(let message):
            return ErrorPayload(code: ErrorPayload.Code.internalError,
                                message: message, dataReason: nil)
        }
    }
}
