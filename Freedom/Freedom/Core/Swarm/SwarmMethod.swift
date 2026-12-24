import Foundation

/// What a page can ask `window.swarm` for.
nonisolated enum SwarmMethod: String, CaseIterable, Sendable {
    case requestAccess, getCapabilities
    case readChunk, readData, readSingleOwnerChunk, readFeedEntry, listFeeds
    case publishData, publishFiles, publishChunk, publishSingleOwnerChunk, getUploadStatus
    case createFeed, updateFeed, writeFeedEntry
    case writeSingleOwnerChunk, getSigningIdentity, getEncryptionKey, deriveSharedSecrets
    case getMessagingIdentity, subscribe, unsubscribe, sendPss, sendGsoc
    case openAct
    case getStorageOwner, getStorageStatus, addBatch, signIn

    /// What a site needs for it.
    enum Tier {
        /// Nothing, and not even to be a site.
        case open
        /// To be told from others.
        case known
        case connect
        /// All below need a connection, and most the user each time.
        case status, publish, feeds, signing, messaging, share, storage
        /// To have subscribed.
        case leave
    }

    private static let prefix = "swarm_"

    init?(name: String) {
        guard name.hasPrefix(Self.prefix) else { return nil }
        self.init(rawValue: String(name.dropFirst(Self.prefix.count)))
    }

    var name: String { Self.prefix + rawValue }

    var tier: Tier {
        switch self {
        case .readChunk, .readData, .readSingleOwnerChunk: .open
        case .getCapabilities, .readFeedEntry, .listFeeds: .known
        case .requestAccess: .connect
        case .getUploadStatus: .status
        case .publishData, .publishFiles, .publishChunk, .publishSingleOwnerChunk: .publish
        case .createFeed, .updateFeed, .writeFeedEntry: .feeds
        case .writeSingleOwnerChunk, .getSigningIdentity, .getEncryptionKey, .deriveSharedSecrets: .signing
        case .getMessagingIdentity, .subscribe, .sendPss, .sendGsoc: .messaging
        case .openAct: .share
        case .getStorageOwner, .getStorageStatus, .addBatch, .signIn: .storage
        case .unsubscribe: .leave
        }
    }

    /// How long a page waits for it, but for the time the user takes.
    var patience: Duration {
        switch self {
        case .readChunk, .readSingleOwnerChunk, .requestAccess, .getCapabilities, .getUploadStatus, .readFeedEntry,
             .listFeeds, .unsubscribe: .seconds(60)
        default: .seconds(300)
        }
    }

    /// It is the user's each time, or by a rule of theirs.
    var isMessage: Bool { self == .sendPss || self == .sendGsoc }

    /// It reads who the node belongs to, which the wallet knows.
    var needsWallet: Bool { [.getStorageOwner, .addBatch, .signIn].contains(self) }

    /// It leaves something on the network, for which the node needs storage.
    var isWrite: Bool {
        tier == .publish || tier == .feeds || isMessage || self == .writeSingleOwnerChunk
    }

    /// Using the wallet, as far as locking it by itself goes.
    var usesWallet: Bool { [.publish, .feeds, .signing].contains(tier) || self == .signIn }
}
