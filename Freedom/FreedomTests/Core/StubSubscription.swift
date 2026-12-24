@testable import Freedom
import Foundation

/// A subscription of the node's, as a test wants it.
@MainActor
final class StubSubscriptionHandle: SwarmSubscriptionHandle {
    var onMessage: (@MainActor (Data) -> Void)?
    var establishError: SwarmSubscriptionError?
    /// Delivered while establishing: how Ant sends a mailbox backlog.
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
