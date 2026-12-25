import FreedomMobile

/// What starting one of the nodes in the app's process came to. They start
/// with a key the engine keeps for them (freedom-core's design 0020).
public enum CoreNodeStart: Sendable, Equatable {
    /// It runs, with the wallet's key or one the app before the engine left.
    case wallet
    /// It runs, with the identity in its own folder.
    case own
    /// The wallet has to be opened once: again then.
    case afterUnlock
    /// The Keychain gives nothing out, as while the phone is locked: again
    /// once it isn't.
    case unavailable
    case failed

    package init(_ code: Int32) {
        self = switch code {
        case FREEDOM_CORE_NODE_WALLET: .wallet
        case FREEDOM_CORE_NODE_OWN: .own
        case FREEDOM_CORE_NODE_AFTER_UNLOCK: .afterUnlock
        case FREEDOM_CORE_NODE_UNAVAILABLE: .unavailable
        default: .failed
        }
    }

    public var runs: Bool { self == .wallet || self == .own }
}
