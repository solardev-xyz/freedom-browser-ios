import Foundation

/// Tells the engine what has changed, one change at a time, for whoever
/// needs it to know.
@MainActor
final class CoreTelling {
    typealias Word = @MainActor () async throws -> Void

    private var telling: Task<Void, Error>?

    /// Returns once nothing is left to tell. `due` is asked again after each
    /// word: more may have changed while it was on its way.
    func settle(by deadline: ContinuousClock.Instant = .now + .seconds(120), due: () -> Word?) async throws {
        while true {
            if telling == nil {
                guard let word = due() else { return }
                telling = Task {
                    defer { telling = nil }
                    try await word()
                }
            }
            try await telling?.value(by: deadline)
        }
    }
}

/// Nothing came in the time there was.
nonisolated struct CoreTimeout: Error {}

nonisolated extension Task where Failure == any Error {
    /// What the task comes to, if that is before `deadline` and still
    /// wanted. The task itself goes on: others may wait for it.
    func value(by deadline: ContinuousClock.Instant) async throws -> Success {
        let (values, feed) = AsyncThrowingStream.makeStream(of: Success.self)
        Task<Void, Never> {
            switch await result {
            case .success(let value):
                feed.yield(value)
                feed.finish()
            case .failure(let error): feed.finish(throwing: error)
            }
        }
        let clock = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(until: deadline, clock: .continuous)
            feed.finish(throwing: CoreTimeout())
        }
        defer { clock.cancel() }
        for try await value in values { return value }
        throw Swift.CancellationError()
    }

    /// The same for work nobody else waits for: it is cancelled when the
    /// wait ends.
    static func value(
        by deadline: ContinuousClock.Instant, of work: @escaping @Sendable () async throws -> Success
    ) async throws -> Success {
        let task = Task { try await work() }
        defer { task.cancel() }
        return try await task.value(by: deadline)
    }
}
