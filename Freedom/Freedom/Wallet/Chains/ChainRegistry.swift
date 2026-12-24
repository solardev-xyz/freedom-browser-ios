import Foundation
import Observation

/// Resolves a chain to its live RPC provider pool. Pools are lazily
/// materialized per chain ID from `ChainStore`; the mainnet pool is
/// injected at init so it stays the same instance that `ENSResolver`
/// and `AnchorCorroboration` hold — ENS and wallet share mainnet
/// quarantine state.
@MainActor
@Observable
final class ChainRegistry {
    @ObservationIgnored private let chainStore: ChainStore
    @ObservationIgnored private let mainnetPool: EthereumRPCPool
    @ObservationIgnored private let poolOrderer: ([URL]) -> [URL]
    @ObservationIgnored private var pools: [Int: EthereumRPCPool] = [:]
    /// Lazy so `WalletRPC`'s back-reference to `self` is safe — `self` is
    /// fully initialized by the time any view pulls the RPC.
    @ObservationIgnored lazy var walletRPC: WalletRPC = WalletRPC(registry: self)
    /// Verified chain-data sources walked ahead of the RPC pool, in
    /// order (Myotis → Colibri, installed by the app at startup; empty →
    /// pool-only, which is what unit tests get). Reference types, so
    /// `WalletRPC` value copies snapshotted at `TransactionService.init`
    /// still see later installations.
    @ObservationIgnored var verifiedSources: [ChainDataSource] = []
    /// Per-chain routing policy overrides for tests; production policy
    /// lives on the `ChainRecord` (see `ChainStore.policy(forChainID:)`).
    @ObservationIgnored var policyOverrides: [Int: ChainAccessPolicy] = [:]

    init(
        chainStore: ChainStore,
        mainnetPool: EthereumRPCPool,
        poolOrderer: @escaping ([URL]) -> [URL] = { $0.shuffled() }
    ) {
        self.chainStore = chainStore
        self.mainnetPool = mainnetPool
        self.poolOrderer = poolOrderer
        // Seed the map with the injected mainnet pool so its instance
        // identity is preserved (ENSResolver holds the same reference).
        self.pools[mainnetPool.chainID] = mainnetPool
    }

    /// The chain-data router every read goes through. Lives on the
    /// wallet RPC so a test that injects a transport there gets the
    /// same router the bridge and the onchain loader use.
    var chainData: ChainDataRouter { walletRPC.router }

    /// The routing policy the router applies for a chain — a test
    /// override when one is set, else the persisted per-chain policy —
    /// sanitized for the chain (unsupported tiers dropped, never empty).
    func policy(forChainID id: Int) -> ChainAccessPolicy {
        (policyOverrides[id] ?? chainStore.policy(forChainID: id)).sanitized(forChainID: id)
    }

    /// Whether a direct answer from this URL is the user's own node
    /// (trust `userConfigured`) rather than a public endpoint's word.
    func isUserConfigured(url: URL, chainID: Int) -> Bool {
        chainStore.isUserAddedRPCURL(url.absoluteString, chainID: chainID)
    }

    /// The installed source implementing a verified tier, if any.
    func source(_ kind: ChainSource) -> ChainDataSource? {
        verifiedSources.first { $0.kind == kind }
    }

    func rpcURLs(for chain: Chain) -> [URL] {
        rpcURLs(forChainID: chain.id)
    }

    func rpcURLs(forChainID id: Int) -> [URL] {
        pool(for: id).availableProviders()
    }

    /// The chain's whole pool, quarantined endpoints included.
    func configuredRPCURLs(forChainID id: Int) -> [URL] {
        pool(for: id).configuredProviders()
    }

    func markSuccess(url: URL, on chain: Chain) {
        markSuccess(url: url, chainID: chain.id)
    }

    func markFailure(url: URL, on chain: Chain) {
        markFailure(url: url, chainID: chain.id)
    }

    func markSuccess(url: URL, chainID: Int) {
        pool(for: chainID).markSuccess(url)
    }

    func markFailure(url: URL, chainID: Int) {
        pool(for: chainID).markFailure(url)
    }

    /// Clear shuffle + quarantine on every materialized pool. Called from
    /// `SettingsView.finish()` so a URL the user just re-added isn't kept
    /// quarantined and so the next request picks a fresh shuffle. Mainnet's
    /// invalidate() is also driven from `ENSResolver.invalidate()` — calling
    /// both is harmless (idempotent reset on the shared instance).
    func invalidateAllPools() {
        for pool in pools.values {
            pool.invalidate()
        }
    }

    /// Lazily materializes a pool for a chain on first request, then
    /// memoizes — quarantine state must persist across calls for backoff
    /// to be meaningful.
    private func pool(for chainID: Int) -> EthereumRPCPool {
        if let existing = pools[chainID] { return existing }
        let store = chainStore
        let pool = EthereumRPCPool(
            chainID: chainID,
            urlSource: { store.rpcURLs(forChainID: chainID) },
            orderer: poolOrderer
        )
        pools[chainID] = pool
        return pool
    }

    /// Exposed for tests + the chain store seed. Single source of truth
    /// for which URLs ship with Gnosis. Refreshed 2026-09-18 against
    /// live probes (Ankr now needs a key, Blast API shut down). One
    /// endpoint per backend: the quorum counts URLs, so two fronts of the
    /// same backend would agree with themselves. `rpc.gnosis.gateway.fm`
    /// was dropped on 2026-10-04 for that reason — it is the same Tenderly
    /// account as `rpc.gnosischain.com` (same `x-tdly-*` rate-limit bucket);
    /// desktop dropped it too (freedom-browser #491).
    static let gnosisURLs: [URL] = [
        URL(string: "https://rpc.gnosischain.com")!,
        URL(string: "https://gnosis-rpc.publicnode.com")!,
        URL(string: "https://gnosis.drpc.org")!,
    ]

    /// Every Gnosis seed that ever shipped (see `legacyPublicRpcProviders`).
    static let legacyGnosisURLs: Set<String> = [
        "https://rpc.gnosischain.com",
        "https://rpc.ankr.com/gnosis",
        "https://gnosis-mainnet.public.blastapi.io",
        "https://gnosis-rpc.publicnode.com",
        "https://gnosis.drpc.org",
        "https://rpc.gnosis.gateway.fm",
    ]
}
