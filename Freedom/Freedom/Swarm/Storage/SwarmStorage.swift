import BigInt
import Foundation
import web3

/// SWIP storage extension: a site pays for a postage batch owned by the
/// user's node wallet, the node adopts it (`POST /v0/storage/connect`),
/// optionally bound to the site's relay so it needs no tokens to upload,
/// and the site can sign the user in with the key that owns the storage.
/// Port of desktop `src/main/swarm/storage-service.js` (#1416).
///
/// This file holds the pure parts: constants, parameter checks, the
/// sign-in message, the PostageStamp ABI, the status shape and the
/// mapping of Ant's connect answers. `SwarmStorageService` does the I/O.
enum SwarmStorage {
    static let gnosisChainID = 100
    static let postageStamp = "0x45a1502382541Cd610CC9068e88727426b696293"
    /// Gnosis block time, for the expiry estimate.
    static let blockSeconds = 5
    /// SWIP §"Limits": `maxStorageBatchesPerOrigin`.
    static let maxBatchesPerOrigin = 16
    static let signInStatement = "Sign in with the key that owns your Swarm storage."
    static let signInResource = "urn:swarm-provider:storage-owner"
    static let chunkBytes = 4096
    /// Ant's connect reads the batch from the chain itself; desktop bounds
    /// it at 2 minutes, not the 17.5 of a funded write.
    static let connectTimeout: TimeInterval = 120
    /// `/addresses`, `/health`, `/stamps`: local reads.
    static let nodeReadTimeout: TimeInterval = 5
    /// The only identity mode iOS can give a batch: Ant stamps with one
    /// key (app-scoped owners need freedom-hq/ant#349).
    static let ownerModes = ["bee-wallet"]

    static let vaultLockedMessage = "Unlock your wallet first."
    static let nodeKeyMismatchMessage =
        "The node isn't using this identity's node key yet; set up the identity again, then retry"
    static let batchInUseMessage = "The node already holds this batch"
    static let rediscoveryMessage =
        "The node is still finding the storage its wallet owns; try again in a few minutes"

    /// A refused storage call: the JSON-RPC error the page gets.
    struct Failure: Error, Equatable {
        let code: Int
        let reason: String?
        let message: String
        var details: SwarmRouter.ErrorDetails = .none
        /// The node may have acted although it didn't answer (a connect
        /// that timed out): keep the claim so the origin can retry.
        var uncertain = false

        static func invalid(_ reason: String, _ message: String, details: SwarmRouter.ErrorDetails = .none) -> Failure {
            Failure(code: SwarmRouter.ErrorPayload.Code.invalidParams, reason: reason, message: message, details: details)
        }
        static func notReady(_ message: String) -> Failure {
            Failure(code: SwarmRouter.ErrorPayload.Code.nodeUnavailable,
                    reason: SwarmRouter.ErrorPayload.Reason.nodeNotReady, message: message)
        }
        static let nodeStopped = Failure(code: SwarmRouter.ErrorPayload.Code.nodeUnavailable,
                                         reason: SwarmRouter.ErrorPayload.Reason.nodeStopped,
                                         message: "The node is not running")
        static let vaultLocked = Failure(code: SwarmRouter.ErrorPayload.Code.internalError,
                                         reason: "vault_locked", message: vaultLockedMessage)
    }

    // MARK: - Parameters

    /// 64 hex characters, optionally `0x`-prefixed, as lower-case hex
    /// without the prefix; `nil` otherwise.
    static func normalizeBatchId(_ raw: Any?) -> String? {
        guard var text = raw as? String else { return nil }
        if text.hasPrefix("0x") { text.removeFirst(2) }
        guard text.utf8.count == 64,
              text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) })
        else { return nil }
        return text.lowercased()
    }

    /// Unknown keys refuse the call (`unsupported_option`).
    static func requireOnly(_ allowed: Set<String>, in params: [String: Any]) throws {
        if let key = params.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw Failure.invalid(SwarmRouter.ErrorPayload.Reason.unsupportedOption,
                                  "unknown parameter \"\(key)\"", details: .option(key))
        }
    }

    /// A relay the extension accepts (SWIP §"Relays"): `wss://…/chunks/stream`,
    /// or `ws://` on a loopback host for testing; no query, fragment or
    /// user info. `nil` for no relay.
    static func validateRelay(_ raw: Any?) throws -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let text = raw as? String,
              let url = URLComponents(string: text),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty else {
            throw Failure.invalid("invalid_relay", "relay must be a wss:// URL")
        }
        guard scheme == "wss" || (scheme == "ws" && isLoopbackHost(host)) else {
            throw Failure.invalid("invalid_relay", "relay must be a wss:// URL")
        }
        guard url.path.hasSuffix("/chunks/stream"), url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil else {
            throw Failure.invalid("invalid_relay", "relay must be a …/chunks/stream endpoint")
        }
        var normalized = url
        normalized.scheme = scheme
        normalized.host = host.lowercased()
        return normalized.string ?? text
    }

    static func relayHost(_ relay: String?) -> String? {
        guard let relay, let url = URLComponents(string: relay), let host = url.host else { return nil }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1"
    }

    // MARK: - Sign-in (EIP-4361)

    private static let rfc3339 = try! NSRegularExpression(
        pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$"#
    )

    struct SignInRequest: Equatable {
        let nonce: String
        let expirationTime: String?
    }

    static func signInRequest(_ params: [String: Any], now: Date = .now) throws -> SignInRequest {
        try requireOnly(["nonce", "expirationTime"], in: params)
        guard let nonce = params["nonce"] as? String, nonce.count >= 8,
              nonce.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }) else {
            throw Failure.invalid(SwarmRouter.ErrorPayload.Reason.invalidParams,
                                  "nonce must be at least 8 alphanumeric characters")
        }
        var expiration: String?
        if let raw = params["expirationTime"], !(raw is NSNull) {
            guard let text = raw as? String,
                  rfc3339.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil,
                  let date = parseRFC3339(text) else {
                throw Failure.invalid(SwarmRouter.ErrorPayload.Reason.invalidParams,
                                      "expirationTime must be an RFC 3339 time")
            }
            guard date > now else {
                throw Failure.invalid(SwarmRouter.ErrorPayload.Reason.invalidParams, "expirationTime is in the past")
            }
            expiration = text
        }
        return SignInRequest(nonce: nonce, expirationTime: expiration)
    }

    static func parseRFC3339(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return withFraction.date(from: text) ?? plain.date(from: text)
    }

    /// Where a sign-in may come from: web origins only (a server checks
    /// the message's domain and URI against its own), so https, or http
    /// on loopback for testing. Returns `(scheme, domain, uri)`.
    static func signInOrigin(_ origin: OriginIdentity) -> (scheme: String, domain: String, uri: String)? {
        guard origin.scheme == .https || (origin.scheme == .http && !origin.isUnencryptedRemote),
              let url = URLComponents(string: origin.key), let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let domain = url.port.map { "\(host):\($0)" } ?? host
        return (scheme, domain, "\(scheme)://\(domain)")
    }

    /// The EIP-4361 message the extension signs: every field but the nonce
    /// and the expiry is the implementation's (SWIP §"swarm_signIn").
    static func signInMessage(
        scheme: String, domain: String, uri: String, address: String,
        nonce: String, issuedAt: Date, expirationTime: String?
    ) -> String {
        let prefix = scheme == "https" ? "" : "\(scheme)://"
        var lines = [
            "\(prefix)\(domain) wants you to sign in with your Ethereum account:",
            Hex.checksummed(address),
            "",
            signInStatement,
            "",
            "URI: \(uri)",
            "Version: 1",
            "Chain ID: \(gnosisChainID)",
            "Nonce: \(nonce)",
            "Issued At: \(issuedAtString(issuedAt))",
        ]
        if let expirationTime { lines.append("Expiration Time: \(expirationTime)") }
        lines.append("Resources:")
        lines.append("- \(signInResource)")
        return lines.joined(separator: "\n")
    }

    /// RFC 3339 UTC in whole seconds, as in the SWIP's test vector.
    static func issuedAtString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    /// EIP-191 `personal_sign` of `message` with `privateKey`: 65 bytes,
    /// `r ‖ s ‖ v` with v ∈ {27, 28}, as 0x-hex.
    static func signPersonal(message: String, privateKey: Data) throws -> String {
        let account = try EthereumAccount(keyStorage: HDKeyStorage(privateKey: privateKey))
        let hex = try account.signMessage(message: Data(message.utf8))
        return hex.hasPrefix("0x") ? hex : "0x" + hex
    }

    // MARK: - PostageStamp contract

    struct ChainBatch: Equatable {
        let owner: String
        let depth: Int
        let bucketDepth: Int
        let immutable: Bool
    }

    static func selector(_ signature: String) -> String {
        Data(signature.utf8).web3.keccak256.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func batchesCall(_ batchId: String) -> String { "0x" + selector("batches(bytes32)") + batchId }
    static func remainingBalanceCall(_ batchId: String) -> String { "0x" + selector("remainingBalance(bytes32)") + batchId }
    static let lastPriceCall = "0x" + selector("lastPrice()")

    private static func words(_ hex: String) -> [String]? {
        var body = hex.lowercased()
        if body.hasPrefix("0x") { body.removeFirst(2) }
        guard body.count % 64 == 0, body.allSatisfy(\.isHexDigit) else { return nil }
        var result: [String] = []
        var index = body.startIndex
        while index < body.endIndex {
            let next = body.index(index, offsetBy: 64)
            result.append(String(body[index..<next]))
            index = next
        }
        return result
    }

    /// `batches(bytes32)`'s six words; `nil` owner for a batch the
    /// contract doesn't hold (owner 0x0).
    static func decodeBatch(_ hex: String) -> ChainBatch?? {
        guard let w = words(hex), w.count >= 4,
              let depth = Int(w[1], radix: 16), let bucketDepth = Int(w[2], radix: 16),
              let flag = Int(w[3].suffix(2), radix: 16) else { return nil }
        let ownerHex = String(w[0].suffix(40))
        if ownerHex.allSatisfy({ $0 == "0" }) { return .some(nil) }
        return .some(ChainBatch(owner: Hex.checksummed("0x" + ownerHex), depth: depth,
                                bucketDepth: bucketDepth, immutable: flag != 0))
    }

    static func decodeUInt(_ hex: String) -> BigUInt? {
        guard let w = words(hex), let first = w.first else { return nil }
        return BigUInt(first, radix: 16)
    }

    /// Now plus `remaining / price` blocks; `nil` when unfunded.
    static func expiresAt(remaining: BigUInt, price: BigUInt, now: Date) -> Date? {
        guard price > 0, remaining > 0 else { return nil }
        let blocks = remaining / price
        guard blocks > 0 else { return nil }
        let seconds = Double(blocks) * Double(blockSeconds)
        return now.addingTimeInterval(seconds)
    }

    // MARK: - Status

    /// One entry of `swarm_getStorageStatus().batches`.
    struct BatchStatus: Equatable {
        let batchId: String
        let owner: String?
        let depth: Int?
        let capacityBytes: Int
        let usedBytes: Int
        let fullness: Double
        let expiresAt: Date?
        let relay: String?
        let usable: Bool
        let reason: String?

        var json: [String: Any] {
            [
                "batchId": batchId,
                "owner": owner ?? NSNull() as Any,
                "depth": depth ?? NSNull() as Any,
                "capacityBytes": capacityBytes,
                "usedBytes": usedBytes,
                "fullness": fullness,
                "expiresAt": expiresAt.map { issuedAtString($0) } ?? NSNull() as Any,
                "relay": relay ?? NSNull() as Any,
                "usable": usable,
                "reason": reason ?? NSNull() as Any,
            ]
        }
    }

    /// The batches an origin added, as the node's raw `/stamps` reports
    /// them now. Reasons in desktop's order: not on the node, expired,
    /// full, propagating (only Ant's own flag), otherwise not usable.
    static func status(
        added: [(batchId: String, relay: String?)], stamps: [[String: Any]], owner: String?, now: Date = .now
    ) -> [BatchStatus] {
        var byId: [String: [String: Any]] = [:]
        for stamp in stamps {
            guard let id = normalizeBatchId(stamp["batchID"]) else { continue }
            byId[id] = stamp
        }
        return added.map { entry in
            guard let s = byId[entry.batchId] else {
                return BatchStatus(batchId: entry.batchId, owner: owner, depth: nil, capacityBytes: 0, usedBytes: 0,
                                   fullness: 0, expiresAt: nil, relay: entry.relay, usable: false, reason: "not-on-node")
            }
            let usable = (s["usable"] as? Bool) ?? false
            let depth = BeeAPIClient.intFromAnyJSON(s["depth"])
            let bucketDepth = BeeAPIClient.intFromAnyJSON(s["bucketDepth"]) ?? 16
            let utilization = BeeAPIClient.intFromAnyJSON(s["utilization"]) ?? 0
            let ttl = BeeAPIClient.intFromAnyJSON(s["batchTTL"]) ?? 0
            let capacity = depth.map { StampMath.effectiveBytes(forDepth: $0) } ?? 0
            let denominator = depth.map { max(1.0, pow(2.0, Double($0 - bucketDepth))) } ?? 1
            let fullness = max(0, min(1, Double(utilization) / denominator))
            let used: Int
            if let stamped = BeeAPIClient.intFromAnyJSON(s["stampedChunks"]) {
                used = stamped * chunkBytes
            } else {
                used = Int(Double(capacity) * fullness)
            }
            let expired = !usable && ttl <= 0
            let reason: String?
            if usable { reason = nil }
            else if expired { reason = "expired" }
            else if fullness >= 1 { reason = "full" }
            else if (s["propagating"] as? Bool) == true { reason = "propagating" }
            else { reason = "not-usable" }
            let relay = (s["relay"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? entry.relay
            return BatchStatus(
                batchId: entry.batchId, owner: owner, depth: depth, capacityBytes: capacity, usedBytes: used,
                fullness: fullness, expiresAt: expired || ttl <= 0 ? nil : now.addingTimeInterval(TimeInterval(ttl)),
                relay: relay, usable: usable, reason: reason
            )
        }
    }

    // MARK: - Ant's connect answer

    /// `POST /v0/storage/connect`, as answered. Desktop's mapping (SS:317-343).
    enum ConnectAnswer: Equatable {
        case adopted
        case status(Int, String)
        /// Timed out or the connection dropped: the node may have
        /// adopted the batch all the same.
        case noAnswer(String)
        case unreachable
    }

    static func failure(for answer: ConnectAnswer) -> Failure? {
        switch answer {
        case .adopted:
            return nil
        case .noAnswer(let message):
            var failure = Failure.notReady(message.isEmpty ? "The node did not answer" : message)
            failure.uncertain = true
            return failure
        case .unreachable:
            return .notReady("The node is not ready")
        case .status(let code, let message):
            switch code {
            case 403: return .invalid("not_batch_owner", "The node does not own this batch")
            case 404 where message.range(of: "batch not found", options: .caseInsensitive) != nil:
                return .invalid("batch_not_found", "No such batch on chain")
            case 404, 405, 501: return .notReady("This node cannot adopt batches yet; update Ant")
            case 410: return .invalid("batch_expired", "The batch's balance has run out")
            case 400 where message.range(of: "relay", options: .caseInsensitive) != nil:
                return .invalid("invalid_relay", message)
            case 503: return .notReady(message.isEmpty ? "The node is not ready" : message)
            default:
                return Failure(code: SwarmRouter.ErrorPayload.Code.internalError, reason: "internal_error",
                               message: message.isEmpty ? "The node could not adopt the batch" : message)
            }
        }
    }

    /// Ant's `/health.walletScan`: while the node is still finding the
    /// batches its wallet owns, `/stamps` can leave out the user's own,
    /// so a claim check would let a site take it. `done` and
    /// `confirming` have listed everything found; no field means an Ant
    /// that doesn't scan.
    static func walletScanFinished(_ health: [String: Any]) -> Bool {
        guard let scan = health["walletScan"] as? [String: Any] else { return true }
        let state = (scan["state"] as? String) ?? ""
        return state == "done" || state == "confirming"
    }
}
