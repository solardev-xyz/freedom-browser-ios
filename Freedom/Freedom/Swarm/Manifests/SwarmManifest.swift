import CryptoKit
import Foundation

/// A capability a bzz-hosted app can declare in its permission manifest
/// (`bzz://<host>/swarm-manifest.json`, or the older
/// `freedom-manifest.json`). Same keys, labels and details as desktop's
/// `CAPABILITY_KEYS` / `CAPABILITY_META` so a manifest reads identically
/// on both platforms.
enum SwarmManifestCapability: String, CaseIterable, Codable, Sendable {
    case publish
    case feeds
    case signing
    case messaging
    /// SWIP storage extension: site-funded batches and sign-in.
    case storage

    var label: String {
        switch self {
        case .publish: "Publish content"
        case .feeds: "Manage feeds"
        case .signing: "Sign Swarm content"
        case .messaging: "Send and receive messages"
        case .storage: "Provide storage"
        }
    }

    var detail: String {
        switch self {
        case .publish: "Use your postage stamps and bandwidth."
        case .feeds: "Create and update app feeds without repeated approval."
        case .signing: "Use an app-scoped publisher identity and this site’s encryption key."
        case .messaging: "Use PSS and GSOC messaging."
        case .storage: "Learn your node’s wallet address, add storage it paid for, and sign you in with that address."
        }
    }

    /// What "Allow all" turns on for this capability, in application
    /// order (connection first — the grants and auto-approve flags live
    /// on the connection row). Desktop's `PROJECTIONS`: feeds and signing
    /// share the identity and the feed grant, and each has its own
    /// auto-approve (SWIP §"What a capability grants").
    var projections: [SwarmManifestProjection] {
        switch self {
        case .publish: [.connection, .autoApprovePublish]
        case .feeds: [.connection, .identity, .feedGrant, .autoApproveFeeds]
        case .signing: [.connection, .identity, .feedGrant, .autoApproveSigning]
        case .messaging: [.connection, .messagingGrant, .autoApproveMessaging]
        // A batch's first add still prompts: auto-approve never answers it.
        case .storage: [.connection, .storageGrant, .autoApproveStorage]
        }
    }
}

/// One piece of per-origin state a manifest capability projects onto.
/// Raw values match desktop's projection keys so the persisted grants
/// file reads the same.
enum SwarmManifestProjection: String, CaseIterable, Codable, Sendable {
    case connection
    case identity
    case feedGrant
    case messagingGrant
    case storageGrant
    case autoApprovePublish = "autoApprove.publish"
    case autoApproveFeeds = "autoApprove.feeds"
    case autoApproveSigning = "autoApprove.signing"
    case autoApproveMessaging = "autoApprove.messaging"
    case autoApproveStorage = "autoApprove.storage"
}

/// A validated manifest — only the fields the sheet and the store use.
struct SwarmManifest: Equatable, Sendable {
    /// Where a site declares its manifest, newest name first (desktop
    /// `MANIFEST_FILES`): `swarm-manifest.json` is the SWIP's name,
    /// `freedom-manifest.json` Freedom's original one, still read so apps
    /// that ship it keep working. Each file carries its own schema.
    static let files: [(name: String, schema: String)] = [
        ("swarm-manifest.json", "swarm-manifest/1"),
        ("freedom-manifest.json", "freedom-manifest/1"),
    ]
    /// Both schemas are the same v1 format, so the new one fingerprints
    /// as the original: records and consent tokens from before the
    /// rename still match, and a rename never prompts.
    static let fingerprintSchemaAliases = ["swarm-manifest/1": "freedom-manifest/1"]
    /// Capabilities the SWIP defines that iOS doesn't implement. A manifest
    /// naming one is still valid (the SWIP lists them); they are neither
    /// asked for nor granted, and the origin's other capabilities work.
    /// None at present.
    static let unsupportedCapabilities: [String] = []
    /// Desktop `MAX_BYTES`: a manifest body larger than this is invalid.
    static let maxBytes = 8 * 1024

    let schema: String
    let name: String
    let description: String
    /// Declared capabilities with the app's reason for each.
    let capabilities: [SwarmManifestCapability: String]

    var declared: [SwarmManifestCapability] {
        SwarmManifestCapability.allCases.filter { capabilities[$0] != nil }
    }

    /// Hash of what the consent is *about* (schema + capability set), so
    /// a wording-only redeploy doesn't invalidate an outstanding token.
    /// Same bytes as desktop's `fingerprint()` (`JSON.stringify` of
    /// `{schema, capabilities: sortedKeys}`).
    var fingerprint: String {
        let keys = capabilities.keys.map(\.rawValue).sorted().map { "\"\($0)\"" }.joined(separator: ",")
        let fingerprintSchema = Self.fingerprintSchemaAliases[schema] ?? schema
        let json = "{\"schema\":\"\(fingerprintSchema)\",\"capabilities\":[\(keys)]}"
        return Self.sha256Hex(Data(json.utf8))
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    enum ValidationError: Swift.Error, Equatable {
        case notAnObject(String)
        case unknownField(String, String)
        case unsupportedSchema
        case invalidName
        case invalidDescription
        case emptyCapabilities
        case invalidReason(String)
        case notJSON
    }

    /// Desktop's `validateManifest`: exact key sets at every level, a
    /// supported schema, and display text that is short and free of
    /// control / bidi characters (it is rendered verbatim on the sheet).
    static func validate(_ data: Data, schema: String = files[0].schema) throws -> SwarmManifest {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw ValidationError.notJSON
        }
        let root = try exactKeys(object, allowed: ["schema", "name", "description", "capabilities"], label: "manifest")
        guard root["schema"] as? String == schema else { throw ValidationError.unsupportedSchema }
        guard let name = root["name"] as? String, !hasUnsafeText(name, maxLength: 32),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError.invalidName
        }
        var description = ""
        if let raw = root["description"] {
            guard let text = raw as? String, !hasUnsafeText(text, maxLength: 160) else {
                throw ValidationError.invalidDescription
            }
            description = text
        }
        let capabilities = try exactKeys(root["capabilities"], allowed: ["swarm"], label: "capabilities")
        let swarm = try exactKeys(
            capabilities["swarm"],
            allowed: SwarmManifestCapability.allCases.map(\.rawValue) + unsupportedCapabilities,
            label: "capabilities.swarm"
        )
        guard !swarm.isEmpty else { throw ValidationError.emptyCapabilities }
        // An unsupported capability must still be well-formed.
        for key in unsupportedCapabilities {
            guard let raw = swarm[key] else { continue }
            let row = try exactKeys(raw, allowed: ["why"], label: "capability \(key)")
            guard let why = row["why"] as? String, !hasUnsafeText(why, maxLength: 140),
                  !why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.invalidReason(key)
            }
        }

        var declared: [SwarmManifestCapability: String] = [:]
        for capability in SwarmManifestCapability.allCases {
            guard let raw = swarm[capability.rawValue] else { continue }
            let row = try exactKeys(raw, allowed: ["why"], label: "capability \(capability.rawValue)")
            guard let why = row["why"] as? String, !hasUnsafeText(why, maxLength: 140),
                  !why.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.invalidReason(capability.rawValue)
            }
            declared[capability] = why
        }
        return SwarmManifest(schema: schema, name: name, description: description, capabilities: declared)
    }

    private static func exactKeys(_ value: Any?, allowed: [String], label: String) throws -> [String: Any] {
        guard let dict = value as? [String: Any] else { throw ValidationError.notAnObject(label) }
        for key in dict.keys where !allowed.contains(key) {
            throw ValidationError.unknownField(label, key)
        }
        return dict
    }

    /// Desktop's `hasUnsafeText`: length counted in code points; C0/C1
    /// controls, bidi overrides / isolates and the line separators are
    /// rejected.
    static func hasUnsafeText(_ value: String, maxLength: Int) -> Bool {
        let scalars = value.unicodeScalars
        guard scalars.count <= maxLength else { return true }
        return scalars.contains { scalar in
            let v = scalar.value
            return v <= 0x1f
                || (0x7f...0x9f).contains(v)
                || (0x202a...0x202e).contains(v)
                || v == 0x2028 || v == 0x2029
                || (0x2066...0x2069).contains(v)
        }
    }
}

/// Outcome of looking for an origin's manifest. Only bytes we actually
/// hold and cannot accept are `invalid` (that prunes manifest-managed
/// authority); anything transport-shaped is `unresolved` and backs off.
enum SwarmManifestDiscovery: Equatable, Sendable {
    /// Not a `bzz://` origin — manifests are only hosted on Swarm.
    case unsupported
    /// Bee answered 404: the app has no manifest.
    case absent
    /// Oversized, non-JSON, schema-violating, or a 4xx other than 404.
    case invalid
    /// Transport failure, 5xx, or a body that died mid-stream.
    case unresolved
    case found(manifest: SwarmManifest, rawHash: String)
}
