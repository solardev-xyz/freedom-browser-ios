import CoreKit
import Foundation
import SwarmKit

/// The app's freedom-core engine. It is opened when something first needs
/// it, and again after one that ended.
@MainActor
final class CoreRuntime {
    /// One run of the engine and the endpoints it knows. What it was told
    /// ends with it, so whatever depends on a run holds it.
    final class Run {
        let session: CoreSession
        let endpoints: CoreEndpoints

        init(session: CoreSession, endpoints: CoreEndpoints) {
            self.session = session
            self.endpoints = endpoints
        }
    }

    typealias Open = @MainActor (CoreEndpoints) async throws -> CoreSession

    /// freedom-core's limit for an engine that keeps failing (design 0018).
    private static let maxStarts = 3
    private static let window = Duration.seconds(60)

    private let open: Open
    private var current: Task<Run, Error>?
    private var starts: [ContinuousClock.Instant] = []

    init(open: @escaping Open) {
        self.open = open
    }

    /// The engine on the app's own files.
    convenience init(shell: CoreShell, root: URL = .applicationSupportDirectory.appending(path: "freedom-core")) {
        // The app still keeps the wallet and all that goes with it itself. So
        // there is always something to take over, and saying otherwise once
        // would end that before it began.
        let profile = CoreProfile(root: root, swarmFolder: SwarmNode.defaultDataDir(), hasOldApp: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        self.init { endpoints in
            do {
                return try await CoreSession.open(profile, appVersion: version, handlers: shell.handlers(endpoints))
            } catch let error as CoreStartError {
                // One that is still there after its end can't end.
                throw error == .running ? CoreEnd.hung : .failed
            }
        }
    }

    /// The app's own. A process has room for one engine, and in the one that
    /// runs the tests it is theirs.
    static func ofTheApp(_ shell: CoreShell) -> CoreRuntime {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return CoreRuntime { _ in throw CoreEnd.failed }
        }
        #endif
        return CoreRuntime(shell: shell)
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
            do {
                return Run(session: try await open(endpoints), endpoints: endpoints)
            } catch {
                if error as? CoreEnd != .hung { current = nil }
                throw error
            }
        }
        current = task
        return try await task.value
    }
}
