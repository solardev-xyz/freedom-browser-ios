import FreedomMobile

/// What starting one of the nodes in the app's process came to. They start
/// with a key the engine keeps for them (freedom-core's design 0020).
public enum CoreNodeStart: Sendable, Equatable {
    /// It runs, with a key of the engine's: the wallet's, or Radicle's of the
    /// app before the engine.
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

/// The node's starts, and those who wait until it has started or stopped.
@MainActor
package final class NodeTurn {
    /// Which start this is. Who stops the node means the one there is, and not
    /// one after it.
    package private(set) var run = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    package init() {}
    nonisolated deinit {}

    package func begins() { run += 1 }

    package func wait() async {
        await withCheckedContinuation { waiting.append($0) }
    }

    package func isOver() {
        let waiting = waiting
        self.waiting = []
        waiting.forEach { $0.resume() }
    }
}
