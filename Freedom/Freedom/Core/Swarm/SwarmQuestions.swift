import Foundation

/// What a page may want of Swarm that the user has a say in. The engine
/// describes what it can; the rest is what the page asks for, as far as the
/// method takes it.
nonisolated enum SwarmQuestion: Equatable, Sendable {
    /// To use Swarm at all.
    case connect
    /// To have what its manifest lists.
    case manifest(ManifestView)
    case publish(PublishView)
    case feed(FeedView)
    case messaging(MessagingView)
    /// To open something that was shared with the user.
    case share(ShareView)
    case storage(StorageView)
}

/// The words of a site's manifest, and the engine's for what it lists.
nonisolated struct ManifestView: Decodable, Equatable, Sendable {
    struct Row: Decodable, Equatable, Identifiable, Sendable {
        let key, label: String
        let detail, why: String?

        var id: String { key }
    }

    let name, description: String
    /// What is new, and what the site gives back.
    let changed, removed: [Row]
    /// It gets an identity of its own with it, or has one already.
    let createsIdentity, preservedIdentity: Bool
    /// It has been agreed to one before.
    let isUpdate: Bool
}

nonisolated struct PublishView: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case data(type: String?, name: String?)
        /// The first few by their names.
        case files(Int, paths: [String])
        case chunk
        /// One that the page has signed itself.
        case signedChunk(owner: String?)
    }

    let content: Content
    let size: Int

    init(_ method: SwarmMethod, _ params: TypedValue) {
        switch method {
        case .publishFiles:
            let files = params["files"]?.items ?? []
            size = files.reduce(0) { $0 + ($1["bytes"]?.byteCount ?? 0) }
            content = .files(files.count, paths: Array(files.lazy.compactMap { $0["path"]?.text(upTo: 100) }.prefix(3)))
        case .publishChunk:
            size = params["data"]?.byteCount ?? 0
            content = .chunk
        case .publishSingleOwnerChunk:
            size = params["data"]?.byteCount ?? 0
            let owner = params["owner"]?.string.map { $0.hasPrefix("0x") ? String($0.dropFirst(2)) : $0 }
            content = .signedChunk(owner: owner.flatMap { $0.isHex(of: 20) ? "0x" + $0 : nil })
        default:
            size = params["data"]?.byteCount ?? 0
            content = .data(type: params["contentType"]?.text(upTo: 256), name: params["name"]?.text(upTo: 256))
        }
    }
}

nonisolated struct FeedView: Equatable, Sendable {
    enum Use: Equatable, Sendable {
        /// The feed's name, unless it is none the method takes.
        case feed(String?)
        case chunk(identifier: String?)
        case signingIdentity
        case encryptionKey
        /// The keys the secrets are shared with.
        case sharedSecrets(with: [String])
    }

    let use: Use
    let identities: [SwarmIdentity]
    let new: SwarmIdentity
    /// The one to begin with.
    let active: String
    /// The feed's own identity. It is the one that signs, so there is nothing
    /// to pick.
    let publisher: SwarmIdentity?

    /// What there is to pick from.
    var choices: [SwarmIdentity] {
        if let publisher { return [publisher] }
        return identities.contains { $0.id == new.id } ? identities : identities + [new]
    }

    /// The site would sign with it from now on, and hasn't so far.
    func isNewToSite(_ identity: SwarmIdentity) -> Bool { publisher != nil && identity.id != siteUses }

    private let siteUses: String?

    /// A chunk under its own name could stand in for another site's.
    func mayUse(_ identity: SwarmIdentity) -> Bool {
        if case .chunk = use, identity.shared == true { return false }
        return identity.unavailable != true
    }

    init(
        _ method: SwarmMethod, _ params: TypedValue, keys: [String], _ known: SwarmIdentities, new: SwarmIdentity,
        publisher: SwarmIdentity? = nil
    ) {
        use = switch method {
        case .updateFeed: .feed(params["feedId"]?.feedName)
        case .writeSingleOwnerChunk:
            .chunk(identifier: params["identifier"]?.string.flatMap { $0.isHex(of: 32) ? $0 : nil })
        case .getSigningIdentity: .signingIdentity
        case .getEncryptionKey: .encryptionKey
        case .deriveSharedSecrets: .sharedSecrets(with: keys)
        default: .feed(params["name"]?.feedName)
        }
        identities = known.identities
        self.new = new
        self.publisher = publisher
        siteUses = known.activeIdentityId
        active = publisher?.id
            ?? identities.first { $0.id == known.activeIdentityId && $0.unavailable != true }?.id ?? new.id
    }
}

nonisolated struct MessagingView: Equatable, Sendable {
    let method: SwarmMethod
    /// To send and get messages at all, and not only this one.
    let isGrant: Bool
    let topic: String?
    let size: Int?

    init(_ method: SwarmMethod, _ params: TypedValue, isGrant: Bool) {
        self.method = method
        self.isGrant = isGrant
        topic = params["topic"]?.text(upTo: 256)
        size = method.isMessage ? params["data"]?.byteCount : nil
    }
}

/// What is opened, and who shared it, as the engine reads the request.
nonisolated struct ShareView: Decodable, Equatable, Sendable {
    let publisher, address, reference, historyAddress: String
    let timestamp: Double?
    let path: String?
    /// The site may open whatever this publisher shares.
    let granted: Bool
}

nonisolated enum StorageView: Equatable, Sendable {
    /// To see and add storage at all, which tells it the node's address.
    case access
    case add(Batch)
    case signIn

    /// A batch, as the engine has read it from Gnosis Chain.
    struct Batch: Decodable, Equatable, Sendable {
        let batchId, owner: String
        let depth, bucketDepth: Int
        let immutable: Bool
        let capacityBytes: Double
        let expiresAt: String?
        /// Whoever is to pass it on.
        let relay, relayHost: String?
        /// More than one server says so, or it is proven.
        let verified: Bool
        /// By this site.
        let addedBefore: Bool
        /// Someone else may have added it already.
        let mayBeClaimed: Bool?
    }
}

nonisolated private extension TypedValue {
    func text(upTo limit: Int) -> String? {
        string.flatMap { !$0.isEmpty && $0.utf8.count <= limit ? $0 : nil }
    }

    /// As the methods take one.
    var feedName: String? {
        string.flatMap { name in
            (1...64).contains(name.utf16.count) && !name.contains("/") && !name.unicodeScalars.contains { $0.value < 32 }
                ? name : nil
        }
    }
}

nonisolated extension String {
    /// So many bytes in hexadecimal digits, and nothing else.
    func isHex(of bytes: Int) -> Bool {
        utf8.count == 2 * bytes && utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
}
