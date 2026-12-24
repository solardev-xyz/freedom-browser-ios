import Foundation
import Colibri
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "Colibri")

/// File-backed `ColibriStorage` rooted at the app's application-support
/// directory. Registered once at app startup so the Colibri verifier's
/// sync-committee state survives across launches.
@MainActor
enum ColibriDiskStorage {
    /// Default storage location: `<app>/Library/Application Support/colibri`.
    nonisolated static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("colibri", isDirectory: true)
    }

    /// Bump ALONGSIDE the colibri-stateless-swift pin in project.pbxproj
    /// whenever the package version changes. The persisted verifier state
    /// (sync-committee snapshots) is version-coupled: 1.1.30 fails
    /// light-client catch-up over 1.1.26-era state files with "invalid
    /// merkle root for finalized header", which silently degrades every
    /// Colibri resolution to the quorum fallback. Wiping on mismatch
    /// costs one fresh checkpointz bootstrap (~seconds); keeping stale
    /// state costs verified resolution entirely.
    /// The pinned colibri-stateless-swift version. Also drives the
    /// proof-request `version` field for checkpoint recovery (below).
    static let packageVersion = "3.2.5"
    private static let storageFormatVersion = packageVersion

    /// 3.2.5 can learn of a new fork from a beacon host, by asking for its
    /// `/eth/v1/config/fork_schedule` before a read. Off on every client,
    /// as on desktop: one more server would see when the user reads
    /// something, and the forks known today are built in. A fork scheduled
    /// later needs a package bump.
    nonisolated static let skipForkSchedule = true

    /// The encoded client version a remote prover routes proof formats
    /// by: `major * 65536 + minor * 256 + patch` of the installed package
    /// (desktop `colibri-runtime.js` `clientVersion` parity — a v3
    /// verifier cannot decode a v2 proof, so manual proof requests must
    /// advertise the installed verifier's version).
    nonisolated static var proofRequestVersion: Int {
        packageVersion.split(separator: ".").reduce(0) { $0 * 256 + (Int($1) ?? 0) }
    }
    private static let storageFormatMarker = "freedom-colibri-storage-version"

    /// One-shot registration. Safe to call multiple times; the underlying
    /// `StorageBridge` is a process global and the last call wins. Tests
    /// register their own adapter and rely on registration order.
    static func register(directory: URL = defaultDirectory()) {
        wipeIfFormatChanged(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let router = Router(persistent: DiskBacked(root: directory))
        Self.router = router
        StorageBridge.registerStorage(router)
        log.info("[colibri] disk storage at \(directory.path, privacy: .public)")
    }

    /// The registered router, if `register` ran (nil in tests that
    /// register their own adapter).
    nonisolated(unsafe) private static var router: Router?

    /// Run `body` with Colibri reading and writing a throwaway in-memory
    /// store instead of the persisted verifier state. Used by checkpoint
    /// recovery, which must bootstrap from a *fresh* committee so the
    /// intercepted checkpointz request actually happens (desktop parity:
    /// a fresh `Map` per verification worker). While `body` runs, chain
    /// reads through Colibri also see the ephemeral store — they still
    /// verify correctly, they just don't persist. Callers serialize.
    nonisolated static func withEphemeralStorage<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        guard let router else {
            // No disk router (unit-test host): still isolate the verifier
            // state so recovery never leaks into a test adapter.
            let fallback = Router(persistent: MemoryBacked())
            StorageBridge.registerStorage(fallback)
            Self.router = fallback
            return try await withEphemeralStorage(body)
        }
        router.beginEphemeral()
        defer { router.endEphemeral() }
        return try await body()
    }

    /// Clears the verifier-state directory once per storage-format bump.
    /// A missing marker also wipes — it covers installs that persisted
    /// state before the marker existed (everything ≤ 1.1.26).
    private static func wipeIfFormatChanged(at directory: URL) {
        let marker = directory.appendingPathComponent(storageFormatMarker)
        if let current = try? String(contentsOf: marker, encoding: .utf8),
           current == storageFormatVersion {
            return
        }
        let hadState = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.isEmpty == false
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? storageFormatVersion.write(to: marker, atomically: true, encoding: .utf8)
        if hadState {
            log.notice("[colibri] wiped verifier state for storage format \(storageFormatVersion, privacy: .public) — fresh checkpointz bootstrap on next use")
        }
    }

}

/// Deliberately `nonisolated` (the target's default isolation is
/// MainActor): Colibri's C core drives the `ColibriStorage` callbacks
/// from arbitrary threads, and a MainActor-isolated class would also get
/// an isolated deinit whose back-deployment shim aborts with a malloc
/// error when `StorageBridge.registerStorage` releases a previously-
/// registered instance (reproduced by the storage-migration tests).
/// Routes Colibri's storage callbacks either to the persistent adapter
/// or, inside `withEphemeralStorage`, to a throwaway in-memory map.
/// Nonisolated + locked: the C core calls from arbitrary threads.
private nonisolated final class Router: ColibriStorage, @unchecked Sendable {
    private let persistent: ColibriStorage
    private let lock = NSLock()
    private var ephemeral: [String: Data]?

    init(persistent: ColibriStorage) { self.persistent = persistent }

    func beginEphemeral() { lock.withLock { ephemeral = [:] } }
    func endEphemeral() { lock.withLock { ephemeral = nil } }

    func get(key: String) -> Data? {
        let scoped: Data?? = lock.withLock { ephemeral.map { $0[key] } }
        if let scoped { return scoped }
        return persistent.get(key: key)
    }
    func set(key: String, value: Data) {
        let handled: Bool = lock.withLock {
            guard ephemeral != nil else { return false }
            ephemeral?[key] = value
            return true
        }
        if !handled { persistent.set(key: key, value: value) }
    }
    func delete(key: String) {
        let handled: Bool = lock.withLock {
            guard ephemeral != nil else { return false }
            ephemeral?.removeValue(forKey: key)
            return true
        }
        if !handled { persistent.delete(key: key) }
    }
}

private nonisolated final class MemoryBacked: ColibriStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: Data] = [:]
    func get(key: String) -> Data? { lock.withLock { map[key] } }
    func set(key: String, value: Data) { lock.withLock { map[key] = value } }
    func delete(key: String) { lock.withLock { _ = map.removeValue(forKey: key) } }
}

private nonisolated final class DiskBacked: ColibriStorage {
    let root: URL
    init(root: URL) { self.root = root }

    func get(key: String) -> Data? {
        try? Data(contentsOf: root.appendingPathComponent(key))
    }
    func set(key: String, value: Data) {
        try? value.write(to: root.appendingPathComponent(key))
    }
    func delete(key: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(key))
    }
}
