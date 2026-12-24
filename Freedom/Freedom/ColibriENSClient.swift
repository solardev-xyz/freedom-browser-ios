import BigInt
import Foundation
import Colibri
import OSLog
import web3

private let log = Logger(subsystem: "com.browser.Freedom", category: "ColibriENS")

/// Cryptographically-verified ENS resolution via the corpus-core Colibri
/// stateless client. Drives a single `eth_call` against the ENS Universal
/// Resolver through a remote prover (`mainnet1.colibri-proof.tech` by
/// default). The verifier runs the EVM locally against proven storage and
/// validates against the Ethereum sync committee — so a successful return
/// has the same trust footing as a sync-committee-attested block, not the
/// looser M-of-K public-RPC agreement the quorum path uses.
///
/// Singleton per `(proverURL, zkProof)` tuple. Settings-driven invalidation
/// rebuilds the underlying `Colibri()` instance.
@MainActor
final class ColibriENSClient {
    static let defaultProverURL = "https://mainnet1.colibri-proof.tech"

    private let settings: SettingsStore
    private let chainStore: ChainStore
    private var cached: Colibri?
    private var cachedKey: String?

    init(settings: SettingsStore, chainStore: ChainStore) {
        self.settings = settings
        self.chainStore = chainStore
    }

    /// Drop the cached `Colibri()` so the next call rebuilds against the
    /// latest settings. Called from `ENSResolver.invalidate()`.
    func invalidate() {
        cached = nil
        cachedKey = nil
    }

    /// Universal Resolver `resolve(bytes name, bytes data)` via Colibri.
    /// Returns the raw ABI-encoded inner result + the resolver address
    /// chosen by the UR. Mirrors `QuorumLeg`'s decode shape so downstream
    /// contenthash / addr decoding is shared.
    func universalResolverCall(
        dnsEncodedName: Data,
        callData: Data
    ) async throws -> (resolvedData: Data, resolverAddress: EthereumAddress) {
        let encoded = try UniversalResolverABI.encodeResolve(name: dnsEncodedName, callData: callData)
        let hex = try await provenEthCall(to: UniversalResolverABI.address, callData: encoded)
        return try UniversalResolverABI.decodeResolveResponse(hex)
    }

    /// One proven eth_call straight to a NameNFT registry (WNS/GNS) with
    /// the inner resolver calldata — no `resolve()` envelope. The raw
    /// return already matches the UR's inner `resolvedData` shape (ABI
    /// `bytes` for contenthash, padded address for addr), so downstream
    /// decoding is shared with the UR path.
    func nameNftCall(
        contract: EthereumAddress,
        callData: Data
    ) async throws -> (resolvedData: Data, resolverAddress: EthereumAddress) {
        let hex = try await provenEthCall(to: contract, callData: callData)
        guard let bytes = hex.web3.hexData, !bytes.isEmpty else {
            throw ColibriENSError.unexpectedResponse(hex)
        }
        return (bytes, contract)
    }

    /// Universal Resolver `reverse(bytes,uint256)` via Colibri. The UR
    /// internally checks forward-resolution and reverts with
    /// `ReverseAddressMismatch(string,bytes)` on spoofed records — that
    /// revert surfaces as `ColibriENSError.revert(data:)`, which
    /// `ENSResolver.colibriReverse` decodes into `.unverified`.
    func universalResolverReverse(
        address: EthereumAddress,
        coinType: BigUInt = UniversalResolverABI.ethereumCoinType
    ) async throws -> String {
        let encoded = try UniversalResolverABI.encodeReverse(address: address, coinType: coinType)
        let hex = try await provenEthCall(to: UniversalResolverABI.address, callData: encoded)
        return UniversalResolverABI.decodeReverseResponse(hex) ?? ""
    }

    /// EIP-3668 callback executor — see `MyotisENSClient.ccipCallback`.
    /// The callback is re-verified by the prover like any other call, so
    /// gateway data never bypasses the proof.
    func ccipCallback(to: String, dataHex: String) async throws -> String {
        guard let callData = dataHex.web3.hexData else {
            throw ColibriENSError.unexpectedResponse(dataHex)
        }
        do {
            return try await provenEthCall(to: EthereumAddress(to), callData: callData)
        } catch ColibriENSError.revert(let data) {
            throw RPCError.executionRevert(data: data)
        }
    }

    /// One eth_call through the Colibri verifier, returning the proven
    /// return data as hex. Errors come back as typed `ColibriENSError`.
    private func provenEthCall(to: EthereumAddress, callData: Data) async throws -> String {
        let paramsJSON = try JSONSerialization.data(withJSONObject: [
            ["to": to.asString(), "data": callData.web3.hexString],
            "latest",
        ])
        let params = String(data: paramsJSON, encoding: .utf8) ?? "[]"
        let client = currentClient()
        let rawResult: Any
        do {
            rawResult = try await client.rpc(method: "eth_call", params: params)
        } catch {
            throw mapColibriError(error)
        }
        guard let hex = rawResult as? String else {
            throw ColibriENSError.unexpectedResponse(String(describing: rawResult))
        }
        return hex
    }

    /// Host of the currently-active prover, for logging and the trust
    /// popover. Reads live settings so a settings flip is reflected
    /// without rebuilding the client.
    var activeProverHost: String {
        URL(string: resolvedProverURL)?.host ?? resolvedProverURL
    }

    // MARK: - Client lifecycle

    private var resolvedProverURL: String {
        let raw = settings.ensColibriProverUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? Self.defaultProverURL : raw
    }

    private var key: String { "\(resolvedProverURL)|\(settings.ensColibriZkProof)" }

    private func currentClient() -> Colibri {
        if let cached, cachedKey == key { return cached }
        let client = Colibri()
        client.chainId = 1
        client.provers = [resolvedProverURL]
        client.zkProof = settings.ensColibriZkProof
        client.privacyMode = .basic
        // Explicit freshness window for "latest"-tag proofs (desktop parity,
        // freedom-browser #116). The 1.1.30 verifier rejects proofs whose
        // block timestamp is older than this, closing the stale-proof gap —
        // set explicitly rather than relying on the binding's default so a
        // future default change upstream can't silently widen our window.
        client.maxLatestAgeSeconds = 60
        client.skipForkSchedule = ColibriDiskStorage.skipForkSchedule
        // `checkpointz` is left empty on purpose: since 1.1.30 the binding
        // falls back to its per-chain public checkpointz defaults at
        // runtime (plus witness verification across the Weak Subjectivity
        // Period in zk mode), which is exactly the hardened behavior we
        // asked corpus-core for.
        // `.basic` (PAP) mode does optimistic `eth_call` execution against
        // execution-layer data (`eth_getProof`, `eth_getCode`) fetched from
        // these RPCs and verified locally against the prover-attested state
        // root — a lying RPC can't forge a Merkle proof, so this is an
        // untrusted data source, not a trusted one. Sourced from the
        // mainnet `ChainRecord` so it tracks the same list `ENSResolver`
        // and `WalletRPC` use.
        client.eth_rpcs = chainStore.rpcURLs(forChainID: Chain.mainnetID)
        cached = client
        cachedKey = key
        log.info("[colibri] client ready prover=\(self.activeProverHost, privacy: .public) zk=\(self.settings.ensColibriZkProof, privacy: .public)")
        return client
    }
}

/// Typed errors out of `ColibriENSClient`. The resolver consumes these to
/// decide between a verified-negative outcome (legitimate `.noContenthash`
/// / `.noResolver`) and a transient failure (network / proof) that should
/// trigger the quorum fallback.
///
/// Shared taxonomy: `MyotisENSClient` throws these too — the resolver's
/// revert classification and fall-through handling are identical for
/// both proven tiers.
enum ColibriENSError: Error {
    /// The `eth_call` ran to completion but the EVM reverted — a fully
    /// verified outcome, not a proof/transport failure. `data` is the
    /// raw revert return-data (`0x`-prefixed hex). Callers ABI-decode it
    /// to tell `OffchainLookup` / `ReverseAddressMismatch` / a bare
    /// "no contenthash" revert apart.
    case revert(data: String)
    /// Proof generation / verification failed (prover outage, sync
    /// committee mismatch, transient binding error). Treated as transient
    /// — caller falls back to quorum when `ensFallbackToQuorum` is on.
    case proofFailed(message: String)
    case network(underlying: Error)
    /// Decode of the proven response failed — indicates a binding/ABI
    /// mismatch if seen.
    case unexpectedResponse(String)
}

private func mapColibriError(_ error: Error) -> ColibriENSError {
    if case let ColibriError.revert(data) = error {
        return .revert(data: data)
    }
    if let urlErr = error as? URLError {
        return .network(underlying: urlErr)
    }
    return .proofFailed(message: String(describing: error))
}

// MARK: - Disk storage adapter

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
    /// a fresh `Map` per verification worker). While `body` runs, other
    /// Colibri users (ENS) also see the ephemeral store — they still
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
