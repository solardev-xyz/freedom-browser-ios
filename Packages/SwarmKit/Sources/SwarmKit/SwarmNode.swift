import CoreKit
import Foundation
import Observation
import FreedomMobile

/// `SwarmNode` is a thin Swift facade over the Rust **Ant** node (`ant-ffi`).
///
/// freedom-core's engine starts it (`freedom_core_start_swarm`), with the
/// wallet's key where there is a wallet. It then serves a **bee-compatible
/// HTTP gateway in-process** on `127.0.0.1:1633`, which the app's bee-HTTP
/// layer (`BeeAPIClient`, `BzzSchemeHandler`, stamps) talks to. There is no
/// separate `antd` process.
public enum SwarmStatus: String, Sendable {
    case idle, starting, running, stopping, stopped, failed
}

public struct SwarmConfig: Sendable {
    public var dataDir: URL
    /// Ant's Gnosis RPC, which makes it build a chain client. The chain
    /// transport answers first. Nil: no chain access.
    public var rpcEndpoint: String?

    public init(dataDir: URL, rpcEndpoint: String?) {
        self.dataDir = dataDir
        self.rpcEndpoint = rpcEndpoint
    }
}

/// The disk chunk cache's figures (`ant_cache_status`, ant v0.5.60).
/// Pinned chunks sit outside the cap and are never evicted or cleared.
public struct SwarmCacheStatus: Equatable, Sendable, Decodable {
    /// False when `chunks.sqlite` couldn't be opened (every figure is 0).
    public let diskEnabled: Bool
    /// Unpinned cached chunks, counted against `capacityBytes`.
    public let usedBytes: UInt64
    public let capacityBytes: UInt64
    public let pinnedBytes: UInt64
    /// `chunks.sqlite` plus its `-wal` / `-shm` on disk.
    public let fileBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case diskEnabled = "disk_enabled"
        case usedBytes = "used_bytes"
        case capacityBytes = "capacity_bytes"
        case pinnedBytes = "pinned_bytes"
        case fileBytes = "file_bytes"
    }

    public init(diskEnabled: Bool, usedBytes: UInt64, capacityBytes: UInt64, pinnedBytes: UInt64, fileBytes: UInt64) {
        self.diskEnabled = diskEnabled
        self.usedBytes = usedBytes
        self.capacityBytes = capacityBytes
        self.pinnedBytes = pinnedBytes
        self.fileBytes = fileBytes
    }
}

/// What `ant_cache_clear` removed.
public struct SwarmCacheClearResult: Equatable, Sendable, Decodable {
    public let freedBytes: UInt64
    public let fileBytesBefore: UInt64
    public let fileBytesAfter: UInt64
    public let status: SwarmCacheStatus

    enum CodingKeys: String, CodingKey {
        case freedBytes = "freed_bytes"
        case fileBytesBefore = "file_bytes_before"
        case fileBytesAfter = "file_bytes_after"
        case status
    }
}

/// The node's rediscovery of the wallet's postage batches and chequebook
/// (`/health.walletScan`, ant v0.5.59 #142). Absent while no background
/// rediscovery runs.
public struct WalletScan: Equatable, Sendable, Decodable {
    /// `pending`, `scanning`, `retrying`, `confirming` or `done`; an
    /// unknown state counts as finished.
    public let state: String
    public let from: Int?
    public let scannedThrough: Int?
    public let head: Int?
    /// Why the last attempt failed (URLs replaced by `<url>`). For the
    /// log, not for display.
    public let error: String?

    public init(state: String, from: Int? = nil, scannedThrough: Int? = nil, head: Int? = nil, error: String? = nil) {
        self.state = state
        self.from = from
        self.scannedThrough = scannedThrough
        self.head = head
        self.error = error
    }

    /// Still looking: the batches it will find are not registered yet, so
    /// the app must not offer to buy storage. `confirming` is not looking
    /// — its batches are registered, only completeness is being confirmed.
    public var isLooking: Bool { ["pending", "scanning", "retrying"].contains(state) }
    public var isRetrying: Bool { state == "retrying" }

    /// 0…1 while scanning with known bounds.
    public var progress: Double? {
        guard let from, let head, let scannedThrough, head > from else { return nil }
        return min(1, max(0, Double(scannedThrough - from) / Double(head - from)))
    }
}

@MainActor
@Observable
public final class SwarmNode {
    public private(set) var status: SwarmStatus = .idle
    public private(set) var peerCount: Int = 0
    public private(set) var walletAddress: String = ""
    public private(set) var log: [String] = []
    /// From `/health`, refreshed with the peer count; nil when no
    /// rediscovery runs.
    public private(set) var walletScan: WalletScan?

    /// Loopback authority the in-process bee gateway binds. Fixed to
    /// bee's default port so the app's `BeeAPIClient` / `BzzSchemeHandler`
    /// reach it with no base-URL change.
    public static let gatewayAuthority = "127.0.0.1:1633"

    /// Ant while it runs, and what it calls of the app's.
    private final class Running: Sendable {
        nonisolated(unsafe) let handle: OpaquePointer
        let transport: ChainTransportBox?
        /// Whoever is in one of its functions. It ends only after them.
        let uses = DispatchGroup()

        init(_ handle: OpaquePointer, _ transport: ChainTransportBox?) {
            (self.handle, self.transport) = (handle, transport)
        }
    }

    private var running: Running?
    /// Starts and ends the node, one after the other.
    private static let lifecycle = DispatchQueue(label: "com.browser.Freedom.swarm", qos: .userInitiated)
    private let turn = NodeTurn()
    private var pollTask: Task<Void, Never>?
    /// Last config handed to `start`, retained so `resume()` can rebind the
    /// gateway with the same RPC after a suspension reaped its loopback
    /// listener.
    private var lastConfig: SwarmConfig?

    /// Host-provided Gnosis JSON-RPC transport (ant's `ant_set_chain_transport`,
    /// issue #77): every chain request the node makes — `eth_call`,
    /// `eth_getLogs`, `eth_sendRawTransaction`, … — is handed to this
    /// closure as a complete JSON-RPC request body and expects a JSON-RPC
    /// response body back, or `nil` for "can't serve" (ant then falls
    /// back to `SwarmConfig.rpcEndpoint`). Called on ant's blocking pool,
    /// possibly concurrently, never on the main thread; blocking inside
    /// it is expected. Set before `start` — the gateway captures its
    /// chain wiring at start.
    public var chainTransport: (@Sendable (String) -> String?)?
    /// Gnosis RPC handed to the `ant_storage_*` calls as their fallback
    /// transport (the installed chain transport answers first). Needed
    /// in every mode: storage can be bought while the node still browses
    /// ultra-light.
    public var storageRPC: String = "https://rpc.gnosischain.com"
    /// Explicitly unverified source ant reads directly, not through the
    /// chain transport (`ant_set_unverified_logs_rpc`), for two scans:
    /// the postage contract's whole log history, which finds batches
    /// another address paid for (ant #344, tens of megabytes on the first
    /// run), and a wallet scan span the transport can't serve in a few
    /// windows. Ant reports the latter as `walletScan.state = confirming`
    /// and re-confirms it in the background through the transport (ant
    /// v0.5.59 #143). Set before `start`; nil leaves it unset.
    public var unverifiedLogsRPC: String?
    /// Bee's swap-enable: pay peers with SWAP cheques from the chequebook
    /// for downloads and uploads past the free tier (ant v0.5.57). ant
    /// defaults it on and does not persist it, so it is applied at every
    /// start; `setSwapEnabled` changes it on a running node.
    public private(set) var swapEnabled: Bool = true
    /// The disk chunk cache's cap, handed to `ant_init_with_config` at
    /// every start (ant doesn't persist it). Nil leaves ant's default.
    /// `setCacheCapacity` changes it on a running node too.
    public var cacheCapacityBytes: UInt64?

    public enum StorageError: Swift.Error, LocalizedError {
        case notRunning
        /// ant's own message ("not enough xDAI: send 0.3 more", …).
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .notRunning: "The Swarm node isn't running."
            case .failed(let message): message
            }
        }
    }

    public init() {}

    public nonisolated static func defaultDataDir() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("swarm", isDirectory: true)
    }

    // MARK: - Start and stop

    /// What the app sets on a node before anyone else has it.
    private final class Setup {
        private let config: SwarmConfig
        private let transport: ChainTransportBox?
        private let unverifiedLogs: String?
        private let swap: Bool
        private(set) var lines: [String] = []
        private(set) var wallet = ""

        init(_ config: SwarmConfig, _ transport: ChainTransportBox?, unverifiedLogs: String?, swap: Bool) {
            (self.config, self.transport) = (config, transport)
            (self.unverifiedLogs, self.swap) = (unverifiedLogs, swap)
        }

        /// `freedom_core_start_swarm`'s callback, on the thread that starts
        /// the node.
        static let callback: @convention(c) (UnsafeMutableRawPointer?, OpaquePointer?) -> Bool = { context, handle in
            guard let context, let handle else { return false }
            return Unmanaged<Setup>.fromOpaque(context).takeUnretainedValue().run(on: handle)
        }

        /// False where the gateway doesn't start: a node without it is none.
        private func run(on handle: OpaquePointer) -> Bool {
            // Before anything builds a chain client, so that Ant's Gnosis
            // requests go through the app's chain data.
            if let transport {
                let rc = ant_set_chain_transport(
                    handle, chainTransportCallback, Unmanaged.passUnretained(transport).toOpaque()
                )
                lines.append(
                    rc == ANT_CHAIN_TRANSPORT_OK
                        ? "chain transport: routed through the app's chain data"
                        : "chain transport not installed (rc=\(rc)); using the pinned RPC"
                )
            }
            // Ant persists neither of these.
            let rc = ant_set_swap_enabled(handle, swap, nil)
            lines.append("swap: \(swap ? "on" : "off")\(rc == 0 ? "" : " (not applied, rc=\(rc))")")
            if let unverifiedLogs {
                var error: UnsafeMutablePointer<CChar>?
                let rc = ant_set_unverified_logs_rpc(handle, unverifiedLogs, &error)
                lines.append(
                    rc == 0 ? "unverified wallet-scan source: \(unverifiedLogs)"
                        : "unverified wallet-scan source not set (rc=\(rc), \(takeError(error)))"
                )
            }
            if let why = startGateway(handle, config) {
                lines.append("start failed: \(why)")
                return false
            }
            wallet = readWalletAddress(handle)
            return true
        }
    }

    /// Starts the node. The engine says whose identity it has; with `own` it
    /// is the one in the node's folder, whatever the engine says.
    @discardableResult
    public func start(_ config: SwarmConfig, session: CoreSession, own: Bool = false) async -> CoreNodeStart {
        guard running == nil, status != .starting, status != .stopping else { return .failed }
        lastConfig = config
        turn.begins()
        status = .starting
        defer { turn.isOver() }
        append("starting ant node, dataDir: \(config.dataDir.path)")
        let transport = chainTransport.map(ChainTransportBox.init)
        let (logs, swap) = (unverifiedLogsRPC, swapEnabled)
        let ant = Self.initConfigJSON(cacheCapacityBytes: cacheCapacityBytes)
        let engine = session.engine
        let (start, node, wallet, lines) = await Self.inTurn { () -> (CoreNodeStart, Running?, String, [String]) in
            try? FileManager.default.createDirectory(at: config.dataDir, withIntermediateDirectories: true)
            let setup = Setup(config, transport, unverifiedLogs: logs, swap: swap)
            var handle: OpaquePointer?
            var error: UnsafeMutablePointer<CChar>?
            let start = withExtendedLifetime(setup) {
                CoreNodeStart(freedom_core_start_swarm(
                    engine, config.dataDir.path, ant, own, Setup.callback,
                    Unmanaged.passUnretained(setup).toOpaque(), &handle, &error
                ))
            }
            var lines = setup.lines
            if let error { lines.append("start failed: \(takeError(error))") }
            return (start, handle.map { Running($0, transport) }, setup.wallet, lines)
        }
        lines.forEach(append)
        guard let node else {
            status = start == .failed ? .failed : .stopped
            append("not started: \(start)")
            return start
        }
        running = node
        walletAddress = wallet
        status = .running
        append("node running · gateway http://\(Self.gatewayAuthority) · \(start == .own ? "own identity" : "wallet") \(wallet)")
        startPolling()
        return start
    }

    /// Ends it, after whatever it is still at, such as its start or a
    /// purchase. Nothing of it runs any more afterwards.
    public func stop() async {
        let run = turn.run
        while turn.run == run, status == .starting || status == .stopping { await turn.wait() }
        guard turn.run == run, let node = running else { return }
        status = .stopping
        defer { turn.isOver() }
        append("shutting down…")
        pollTask?.cancel()
        pollTask = nil
        running = nil
        await Self.inTurn {
            node.uses.wait()
            // Ant waits for the calls it has in the chain transport.
            withExtendedLifetime(node) { freedom_core_stop_swarm() }
        }
        status = .stopped
        walletAddress = ""
        peerCount = 0
        walletScan = nil
        append("stopped")
    }

    private nonisolated static func inTurn<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { done in lifecycle.async { done.resume(returning: work()) } }
    }

    /// Calls one of Ant's functions, which can take minutes, off the main
    /// actor. Nil while the node doesn't run.
    private func use<Result: Sendable>(_ call: @escaping @Sendable (OpaquePointer) -> Result) async -> Result? {
        guard let node = running else { return nil }
        node.uses.enter()
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = call(node.handle)
                node.uses.leave()
                done.resume(returning: result)
            }
        }
    }

    /// Recover the in-process node after an iOS background suspension.
    ///
    /// A long suspension lets the OS reap the node's libp2p sockets
    /// without a FIN, so the peer count still *looks* healthy and the
    /// swarm's count-gated maintenance never re-dials — the next
    /// `bzz://` retrieval hangs and the page renders blank (ant #12).
    /// `ant_resume` forces a fresh bootstrap dial past those gates and
    /// leaves healthy peers untouched, so a short-background resume is
    /// ~a no-op. If the gateway's loopback listener was also torn down
    /// (`/health` unreachable), rebind it — `ant_resume` recovers the
    /// swarm only. Safe to call on every foreground; no-op unless the
    /// node is running.
    public func resume() async {
        guard status == .running else { return }
        let line = await use { handle -> String in
            var error: UnsafeMutablePointer<CChar>?
            let rc = ant_resume(handle, &error)
            return rc == 0 ? "resume: swarm redial kicked" : "resume: ant_resume rc=\(rc) (\(takeError(error)))"
        }
        if let line { append(line) }
        guard await !Self.gatewayHealthy(), let config = lastConfig else { return }
        // Its loopback listener was reaped during the suspension. Stopping
        // the gateway clears the dead one, so that it can bind again.
        let why = await use { handle -> String? in
            ant_stop_gateway(handle)
            return startGateway(handle, config)
        }
        if let why { append(why.map { "resume: gateway rebind failed (\($0))" } ?? "resume: gateway rebound") }
    }

    // MARK: - Storage plans (ant_storage_*)

    /// Price a plan: `ant_storage_quote` JSON (see `StorageQuote`).
    public func storageQuote(depth: UInt8, days: UInt64) async throws -> String {
        try await storageCall { handle, rpc, err in ant_storage_quote(handle, rpc, depth, days, err) }
    }

    /// Buy and activate a plan funded only with xDAI held by the node
    /// wallet. Submits real transactions and blocks until they confirm.
    /// `maxXdaiWei` caps the xDAI→xBZZ swap: the `swap_input` of the
    /// quote the user approved (ant refuses a swap that has since become
    /// dearer instead of spending more).
    public func storageBuyXdai(depth: UInt8, amountPerChunk: String, immutable: Bool, maxXdaiWei: String) async throws -> String {
        try await storageCall { handle, rpc, err in
            amountPerChunk.withCString { amount in
                maxXdaiWei.withCString { cap in
                    ant_storage_buy_xdai(handle, rpc, depth, amount, immutable ? 1 : 0, cap, err)
                }
            }
        }
    }

    public func storageTopupQuote(days: UInt64) async throws -> String {
        try await storageCall { handle, rpc, err in ant_storage_topup_quote(handle, rpc, days, err) }
    }

    /// Extend the connected plan; `maxXdaiWei` is the approved top-up
    /// quote's `swap_input`, as for `storageBuyXdai`.
    public func storageTopupXdai(amountPerChunk: String, maxXdaiWei: String) async throws -> String {
        try await storageCall { handle, rpc, err in
            amountPerChunk.withCString { amount in
                maxXdaiWei.withCString { cap in ant_storage_topup_xdai(handle, rpc, amount, cap, err) }
            }
        }
    }

    /// Deploy (or rediscover / reuse) the node's chequebook and switch
    /// settlement on. Idempotent; a deploy costs xDAI gas. Returns the
    /// chequebook address.
    public func deployChequebook() async throws -> String {
        try await storageCall { handle, rpc, err in ant_deploy_chequebook(handle, rpc, err) }
    }

    /// Connect a plan the node wallet owns, by its batch id, and set up
    /// settlement as a purchase does: for one that was bought after ant
    /// stopped waiting for its receipt.
    public func storageConnect(batchID: String) async throws {
        _ = try await storageCall { handle, rpc, err in
            batchID.withCString { ant_storage_connect_batch(handle, rpc, $0, err) }
        }
    }

    /// `ant_storage_status` JSON (the connected plan).
    public func storageStatus() async throws -> String {
        try await storageCall { handle, _, err in ant_storage_status(handle, err) }
    }

    /// `ant_storage_settlement_deposit` JSON (see `SettlementDeposit`).
    public func settlementDeposit() async throws -> String {
        try await storageCall { handle, rpc, err in ant_storage_settlement_deposit(handle, rpc, err) }
    }

    /// Fund the chequebook up to the settlement target from xDAI. Real
    /// transactions; blocks until confirmed. `maxXdaiWei` is the
    /// `swap_input` of the deposit status the user acted on ("0" allows
    /// no swap: only xBZZ the wallet already holds is deposited).
    public func settlementTopup(maxXdaiWei: String) async throws -> String {
        try await storageCall { handle, rpc, err in
            maxXdaiWei.withCString { ant_storage_settlement_topup(handle, rpc, $0, err) }
        }
    }

    /// Run one `ant_storage_*` call off the main actor with the live
    /// handle and the storage RPC. ant returns a malloc'd JSON string or
    /// NULL plus an error string; both are freed here.
    private func storageCall(
        _ call: @escaping @Sendable (OpaquePointer, UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> UnsafeMutablePointer<CChar>?
    ) async throws -> String {
        let rpc = storageRPC
        let answer = await use { handle -> Result<String, StorageError> in
            var error: UnsafeMutablePointer<CChar>?
            guard let result = call(handle, rpc, &error) else { return .failure(.failed(takeError(error))) }
            defer { ant_free_string(result) }
            return .success(String(cString: result))
        }
        guard let answer else { throw StorageError.notRunning }
        return try answer.get()
    }

    // MARK: - Internals

    /// `GET /health` with a tight timeout — true only on a live `200`.
    /// Used by `resume()` to decide whether the loopback listener
    /// survived the suspension.
    private nonisolated static func gatewayHealthy() async -> Bool {
        guard let url = URL(string: "http://\(gatewayAuthority)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (_, response) = try? await URLSession.shared.data(for: req) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func startPolling() {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let node = self.running else { break }
                let count = ant_peer_count(node.handle)
                self.peerCount = count < 0 ? 0 : Int(count)
                // Outer nil: /health unreadable, keep the last value.
                if let scan = await Self.readWalletScan(), scan != self.walletScan {
                    self.walletScan = scan
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// `ant_init_with_config`'s JSON: "" means every default (exactly
    /// `ant_init`). Unknown keys are an error in ant, so only set ones.
    public nonisolated static func initConfigJSON(cacheCapacityBytes: UInt64?) -> String {
        guard let cacheCapacityBytes else { return "" }
        return "{\"cache_capacity_bytes\":\(cacheCapacityBytes)}"
    }

    // MARK: - Chunk cache (ant v0.5.60)

    /// The cache's figures; nil while the node isn't running.
    public func cacheStatus() async -> SwarmCacheStatus? {
        await use { handle -> SwarmCacheStatus? in
            var err: UnsafeMutablePointer<CChar>?
            guard let ptr = ant_cache_status(handle, &err) else {
                _ = takeError(err)
                return nil
            }
            defer { ant_free_string(ptr) }
            return try? JSONDecoder().decode(SwarmCacheStatus.self, from: Data(String(cString: ptr).utf8))
        } ?? nil
    }

    /// Set the cap now (evicting the oldest unpinned chunks down to it)
    /// and for every later start. Off the main thread: ant blocks until
    /// the eviction is done. Returns ant's error, if any; the new cap is
    /// applied even then (ant's contract), so keep the saved setting.
    @discardableResult
    public func setCacheCapacity(_ bytes: UInt64) async -> String? {
        cacheCapacityBytes = bytes
        let line = await use { handle -> String? in
            var err: UnsafeMutablePointer<CChar>?
            let rc = ant_cache_set_capacity(handle, bytes, &err)
            return rc == 0 ? nil : "rc=\(rc): \(takeError(err))"
        }
        guard let line else { return nil }
        append(line.map { "cache cap not fully applied (\($0))" } ?? "cache cap: \(bytes) bytes")
        return line
    }

    public enum CacheError: Swift.Error, LocalizedError {
        case notRunning
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .notRunning: "The Swarm node isn't running."
            case .failed(let message): message
            }
        }
    }

    /// Remove every unpinned chunk and give the space back to the OS
    /// where ant can. Pinned and published content stays.
    public func clearCache() async throws -> SwarmCacheClearResult {
        let outcome = await use { handle -> Result<SwarmCacheClearResult, CacheError> in
            var err: UnsafeMutablePointer<CChar>?
            guard let ptr = ant_cache_clear(handle, &err) else {
                return .failure(.failed(takeError(err)))
            }
            defer { ant_free_string(ptr) }
            guard let result = try? JSONDecoder().decode(SwarmCacheClearResult.self, from: Data(String(cString: ptr).utf8)) else {
                return .failure(.failed("Unexpected answer from the Swarm node"))
            }
            return .success(result)
        }
        guard let outcome else { throw CacheError.notRunning }
        let result = try outcome.get()
        append("cache cleared: \(result.freedBytes) bytes freed, file \(result.fileBytesBefore) → \(result.fileBytesAfter) bytes")
        return result
    }

    /// Switch SWAP payments on the running node, and for every later start.
    public func setSwapEnabled(_ enabled: Bool) {
        swapEnabled = enabled
        Task {
            let line = await use { handle -> String in
                var err: UnsafeMutablePointer<CChar>?
                let rc = ant_set_swap_enabled(handle, enabled, &err)
                return rc == 0 ? "swap: \(enabled ? "on" : "off")" : "swap switch failed (rc=\(rc), \(takeError(err)))"
            }
            if let line { append(line) }
        }
    }

    /// `/health.walletScan`: `.some(nil)` when the field is absent, nil
    /// when `/health` could not be read (keep the last value).
    private nonisolated static func readWalletScan() async -> WalletScan?? {
        guard let url = URL(string: "http://\(gatewayAuthority)/health") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        struct Health: Decodable { let walletScan: WalletScan? }
        guard let health = try? JSONDecoder().decode(Health.self, from: data) else { return nil }
        return .some(health.walletScan)
    }

    private func append(_ line: String) {
        let ts = Date().formatted(date: .omitted, time: .standard)
        log.append("\(ts)  \(line)")
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }
}

// MARK: - Ant's functions

/// Serves the bee-compatible gateway. Nil, or why it doesn't start.
private func startGateway(_ handle: OpaquePointer, _ config: SwarmConfig) -> String? {
    var error: UnsafeMutablePointer<CChar>?
    let serves = ant_start_gateway(
        handle, SwarmNode.gatewayAuthority, config.rpcEndpoint != nil, config.rpcEndpoint, &error
    )
    return serves ? nil : takeError(error)
}

/// The node's Ethereum address; "" if it can't say.
private func readWalletAddress(_ handle: OpaquePointer) -> String {
    var error: UnsafeMutablePointer<CChar>?
    guard let info = ant_account_info(handle, &error) else {
        _ = takeError(error)
        return ""
    }
    defer { ant_free_string(info) }
    struct Account: Decodable { let eth_address: String }
    return (try? JSONDecoder().decode(Account.self, from: Data(String(cString: info).utf8)))?.eth_address ?? ""
}

/// Copies and frees an error message of Ant's.
private func takeError(_ error: UnsafeMutablePointer<CChar>?) -> String {
    guard let error else { return "unknown error" }
    defer { ant_free_string(error) }
    return String(cString: error)
}

// MARK: - Chain transport plumbing

/// The `host_ctx` behind `ant_set_chain_transport`: owns the Swift
/// closure for as long as ant may call it.
final class ChainTransportBox: @unchecked Sendable {
    let serve: @Sendable (String) -> String?
    init(_ serve: @escaping @Sendable (String) -> String?) { self.serve = serve }
}

/// `ant_chain_transport` C entry point. Runs on ant's blocking pool; the
/// returned buffer is `malloc`'d (`strdup`) and freed by ant with `free(3)`.
private let chainTransportCallback: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>? = { request, ctx in
    guard let request, let ctx else { return nil }
    let box = Unmanaged<ChainTransportBox>.fromOpaque(ctx).takeUnretainedValue()
    guard let response = box.serve(String(cString: request)) else { return nil }
    return strdup(response)
}
