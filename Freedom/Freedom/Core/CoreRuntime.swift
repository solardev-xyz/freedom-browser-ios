import CoreKit
import Foundation
import SwarmKit

/// Whoever shows what the engine has. A run knows nothing of the one before
/// it, and the wallet is locked when it begins.
@MainActor
protocol CoreListener: AnyObject {
    func began(_ run: CoreRuntime.Run)
    func heard(_ event: CoreEvent)
    /// The run that `began` is over: `closed` where the app wanted that.
    func ended(_ end: CoreEnd)
}

/// The app's freedom-core engine. It is opened when something first needs
/// it, and again after one that ended.
@MainActor
final class CoreRuntime {
    /// One run of the engine and the endpoints it knows. What it was told
    /// ends with it, so whatever depends on a run holds it.
    final class Run {
        let session: CoreSession
        let endpoints: CoreEndpoints
        /// Whether the engine has what the app before it kept.
        let oldApp: CoreOldApp

        init(session: CoreSession, endpoints: CoreEndpoints, oldApp: CoreOldApp) {
            self.session = session
            self.endpoints = endpoints
            self.oldApp = oldApp
        }
    }

    typealias Open = @MainActor (CoreEndpoints, AsyncStream<CoreEvent>.Continuation) async throws -> CoreSession

    /// freedom-core's limit for an engine that keeps failing (design 0018).
    private static let maxStarts = 3
    private static let window = Duration.seconds(60)

    private let open: Open
    private var current: Task<Run, Error>?
    private var starts: [ContinuousClock.Instant] = []
    private var listeners: [Listener] = []

    private struct Listener { weak var it: (any CoreListener)? }

    init(open: @escaping Open) {
        self.open = open
    }

    /// The app's own, on the app's files. A process has room for one engine,
    /// and in the one that runs the tests it is theirs.
    ///
    /// `hasOldApp` says whether the app has kept anything itself. The engine
    /// loads nothing until it has that too, and takes the first "no" for
    /// good.
    static func ofTheApp(
        _ shell: CoreShell, handlers: [String: CoreSession.Handler], hasOldApp: @escaping @MainActor () -> Bool
    ) -> CoreRuntime {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return CoreRuntime { _, _ in throw CoreEnd.failed }
        }
        #endif
        let root = URL.applicationSupportDirectory.appending(path: "freedom-core")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return CoreRuntime { endpoints, events in
            let profile = CoreProfile(root: root, swarmFolder: SwarmNode.defaultDataDir(), hasOldApp: hasOldApp())
            do {
                return try await CoreSession.open(
                    profile, appVersion: version, handlers: shell.handlers(endpoints).merging(handlers) { $1 },
                    events: events
                )
            } catch let error as CoreStartError {
                // One that is still there after its end can't end.
                throw error == .running ? CoreEnd.hung : .failed
            }
        }
    }

    /// The engine that runs, or a new one.
    func run() async throws -> Run {
        while let current {
            let run = try await current.value
            guard let end = await run.session.endIfOver() else { return run }
            // One that hangs still runs, and there can't be two.
            if end == .hung { throw end }
            // Whoever else waited may have started the next one already.
            if self.current == current { self.current = nil }
        }
        let now = ContinuousClock.now
        starts.removeAll { now - $0 > Self.window }
        guard starts.count < Self.maxStarts else { throw CoreEnd.failed }
        starts.append(now)
        let task = Task {
            let endpoints = CoreEndpoints()
            let (events, feed) = AsyncStream.makeStream(of: CoreEvent.self)
            do {
                let session = try await open(endpoints, feed)
                let run = Run(session: session, endpoints: endpoints, oldApp: await session.oldApp)
                tell { $0.began(run) }
                pass(on: events, of: session)
                return run
            } catch {
                if error as? CoreEnd != .hung { current = nil }
                throw error
            }
        }
        current = task
        tellWhere(task)
        return try await task.value
    }

    /// A request of the app itself. The user's "Cancel" is Swift's own.
    func ask<Answer: Decodable & Sendable>(
        _ method: String, _ params: some Encodable & Sendable = CoreSession.Nothing(),
        as caller: CoreCaller = .chrome, deadline: CoreDeadline = .vault
    ) async throws -> Answer {
        do {
            return try await run().session.request(method, params, as: caller, deadline: deadline)
        } catch let error as CoreError where error.code == "key_store_cancelled" {
            throw CancellationError()
        }
    }

    /// Ends the engine and opens the next.
    func restart() async throws {
        await (try? current?.value)?.session.close()
        _ = try await run()
    }

    // MARK: - Where the app is

    /// When the app left the screen, while it is away. The wallet is locked
    /// a while after that, also where iOS doesn't let the engine run by
    /// then, and payments aren't followed meanwhile.
    private var leftAt: Date?
    var isAway: Bool { leftAt != nil }
    /// The run that last heard where the app is, and what it heard. One that
    /// has heard nothing takes the app to be in front.
    private var knows: (run: Run, leftAt: Date?)?
    private let telling = CoreTelling()

    func left(at time: Date = .now) {
        leftAt = time
        if let current { tellWhere(current) }
    }

    func returned() {
        leftAt = nil
        if let current { tellWhere(current) }
    }

    private func tellWhere(_ current: Task<Run, Error>) {
        Task {
            guard let run = try? await current.value else { return }
            try? await telling.settle { [self] in
                let knew = knows?.run === run ? knows?.leftAt : nil
                guard leftAt != knew else { return nil }
                let now = leftAt
                return {
                    self.knows = (run, now)
                    let _: CoreSession.Nothing = try await run.session.request(
                        "host.lifecycle", Whereabouts(leftAt: now), as: .shell, deadline: .immediate
                    )
                }
            }
        }
    }

    nonisolated private struct Whereabouts: Encodable {
        let state: String
        let left_at_ms: Int?

        init(leftAt: Date?) {
            state = leftAt == nil ? "active" : "background"
            left_at_ms = leftAt.map { Int($0.timeIntervalSince1970 * 1000) }
        }
    }

    // MARK: - What it says by itself

    /// Tells `listener` of every run from now on, for as long as it lives.
    func add(_ listener: any CoreListener) {
        listeners.removeAll { $0.it == nil }
        listeners.append(Listener(it: listener))
    }

    private func tell(_ word: (any CoreListener) -> Void) {
        listeners.compactMap(\.it).forEach(word)
    }

    private func pass(on events: AsyncStream<CoreEvent>, of session: CoreSession) {
        Task { [weak self, weak session] in
            for await event in events { self?.tell { $0.heard(event) } }
            let end = await session?.ended() ?? .closed
            self?.tell { $0.ended(end) }
        }
    }
}
