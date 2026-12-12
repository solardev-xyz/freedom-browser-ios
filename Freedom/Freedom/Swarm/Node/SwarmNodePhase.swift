import Foundation
import SwarmKit

/// Where the Swarm node stands for a page's call (SWIP §"4900 reasons").
enum SwarmNodePhase: Equatable, Sendable {
    /// Running: calls go through.
    case ready
    /// Starting, being restarted by the app (a new identity after a vault
    /// import or wipe), or enabled but not started yet. SWIP: the
    /// implementation SHOULD hold calls for a bounded time rather than
    /// fail them, and reports `node-not-ready` meanwhile.
    case comingUp
    /// Turned off, failed, or stopping for good: `node-stopped`.
    case off

    static func of(status: SwarmStatus, identitySwapping: Bool, enabled: Bool) -> Self {
        // A swap stops the node and starts it again under the new key; the
        // stop in between is not the user turning it off.
        if identitySwapping { return .comingUp }
        switch status {
        case .running: return .ready
        case .starting: return .comingUp
        case .idle: return enabled ? .comingUp : .off
        case .stopping, .stopped, .failed: return .off
        }
    }
}
