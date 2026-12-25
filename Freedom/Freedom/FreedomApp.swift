import SwiftUI
import WebKit
import OSLog
import SwiftData
import SwarmKit
import IPFSKit
import MyotisKit
import RadicleKit

@main
struct FreedomApp: App {
    @State private var swarm: SwarmNode
    @State private var ipfs: IPFSNode
    @State private var myotis: MyotisNode
    @State private var radicle: RadicleNode
    @State private var radicleSeedTracker: RadicleSeedTracker
    /// freedom-core's engine, and all that has to do with it.
    @State private var core: AppCore
    @State private var settings: SettingsStore
    @State private var historyStore: HistoryStore
    @State private var bookmarkStore: BookmarkStore
    @State private var faviconStore: FaviconStore
    @State private var tabStore: TabStore
    @State private var chainStore: ChainStore
    @State private var beeReadiness: BeeReadiness
    @State private var stampService: StampService
    @State private var storageFunding: StorageFundingController
    @State private var beeWalletInfo: BeeWalletInfo
    @State private var walletBalances: WalletBalanceStore
    @State private var adblock: AdblockService
    @State private var adblockUpdate: AdblockUpdateService
    @Environment(\.scenePhase) private var scenePhase
    private let modelContainer: ModelContainer

    init() {
        do {
            let container = try ModelContainer(
                for: TabRecord.self, HistoryEntry.self, Bookmark.self, Favicon.self,
                DappPermission.self, SwarmPermission.self, SwarmFeedRecord.self, SwarmFeedIdentity.self,
                SwarmPublishHistoryRecord.self, RadiclePermission.self, WalletTransactionRecord.self,
                ChainRecord.self
            )
            self.modelContainer = container
            let history = HistoryStore(context: container.mainContext)
            let bookmarks = BookmarkStore(context: container.mainContext)
            let settings = SettingsStore()
            // The chains the app starts with, before anything reads them.
            let chainStore = ChainStore(context: container.mainContext, settings: settings)
            // Colibri's verifier persists sync-committee state across
            // launches. Register the disk-backed storage adapter once at
            // startup, before any code path can construct a Colibri client.
            ColibriDiskStorage.register()
            let myotisInstance = MyotisNode()
            // Host seed pins for cold starts (see docs/myotis-seed-pins.md):
            // one bundled list per network, a random subset pushed per boot.
            myotisInstance.seedEnodes = [
                .mainnet: MyotisSeedPins.load(Bundle.main.url(forResource: "seeds-mainnet", withExtension: "json")),
                .gnosis: MyotisSeedPins.load(Bundle.main.url(forResource: "seeds-gnosis", withExtension: "json")),
            ]
            // Stale-anchor recovery corroborates each quorum checkpoint
            // with a disposable Colibri verifier (desktop PR #353
            // parity). Without it a stale anchor blocks as unsupported.
            myotisInstance.checkpointCorroborator = ColibriCheckpointCorroborator()
            self._myotis = State(wrappedValue: myotisInstance)
            self._historyStore = State(wrappedValue: history)
            self._bookmarkStore = State(wrappedValue: bookmarks)
            self._settings = State(wrappedValue: settings)
            self._chainStore = State(wrappedValue: chainStore)
            let swarmInstance = SwarmNode()
            // The postage contract's log history (tens of megabytes, once)
            // is read straight from this explicitly unverified source, past
            // freedom-core. The wallet scan falls back to it when the bridge
            // can't serve one, and is then re-confirmed (ant #143).
            swarmInstance.unverifiedLogsRPC = SwarmDefaults.pinnedGnosisRPC
            swarmInstance.setSwapEnabled(settings.swarmSwapEnabled)
            swarmInstance.cacheCapacityBytes = UInt64(settings.swarmCacheCapacityBytes)
            self._swarm = State(wrappedValue: swarmInstance)
            let ipfsInstance = IPFSNode()
            self._ipfs = State(wrappedValue: ipfsInstance)
            let readiness = BeeReadiness(swarm: swarmInstance)
            self._beeReadiness = State(wrappedValue: readiness)
            let stamps = StampService(swarm: swarmInstance, settings: settings)
            let walletInfo = BeeWalletInfo(swarm: swarmInstance, settings: settings)
            self._stampService = State(wrappedValue: stamps)
            self._beeWalletInfo = State(wrappedValue: walletInfo)
            let radicleInstance = RadicleNode()
            self._radicle = State(wrappedValue: radicleInstance)
            let radicleTracker = RadicleSeedTracker(node: radicleInstance)
            self._radicleSeedTracker = State(wrappedValue: radicleTracker)
            let core = AppCore(
                context: container.mainContext, settings: settings, chainStore: chainStore, myotis: myotisInstance,
                swarm: swarmInstance, radicle: radicleInstance, fetches: radicleTracker,
                whyNoStorage: {
                    // What hasn't been read yet isn't missing, nor is what
                    // the node still looks for (desktop #534).
                    guard readiness.state == .ready, stamps.hasLoaded,
                          WalletScanCopy.looking(swarmInstance.walletScan, hasUsableStorage: stamps.hasUsableStamps) == nil
                    else { return "node-not-ready" }
                    return stamps.hasUsableStamps ? nil : "no-usable-stamps"
                }
            )
            self._core = State(wrappedValue: core)
            // Ant's Gnosis reads and broadcasts go where the wallet's do
            // (desktop PR #419 parity) instead of to the pinned RPC.
            let antChain = AntChainBridge(chains: core.chains)
            swarmInstance.chainTransport = antChain.transport
            // Storage plans are bought node-side (`ant_storage_*`); the
            // calls fall back to the pinned RPC when the chain transport
            // can't serve.
            swarmInstance.storageRPC = SwarmDefaults.pinnedGnosisRPC
            let storageFunding = StorageFundingController(ffi: .live(swarmInstance, chain: antChain))
            // The running gateway lists a bought batch at once, but only
            // a repeated (idempotent) gateway start lets it adopt the
            // chequebook the buy deployed.
            // ant v0.5.52+: a C-API buy / deploy updates the running
            // gateway's chequebook slot itself; only the app's caches
            // need a re-read.
            let adoptChainState: @MainActor () async -> Void = {
                await readiness.refreshChequebookAddress()
                await walletInfo.refresh()
            }
            storageFunding.onActivated = { purchase in
                stamps.expectNewPlan()
                await stamps.refreshStamps()
                if case .buy = purchase { await adoptChainState() } else { await walletInfo.refresh() }
            }
            storageFunding.onSettlementSetUp = adoptChainState
            self._storageFunding = State(wrappedValue: storageFunding)
            self._walletBalances = State(wrappedValue: WalletBalanceStore(rpc: WalletRPC(chains: core.chains)))
            myotisInstance.onAvailabilityChange = { [weak names = core.names] chain, _ in
                names?.lightClientChanged(chainId: chain)
            }
            let favicons = FaviconStore(context: container.mainContext, ensResolver: core.names)
            self._faviconStore = State(wrappedValue: favicons)
            let adblockService = AdblockService(settings: settings)
            self._adblock = State(wrappedValue: adblockService)
            self._adblockUpdate = State(wrappedValue: AdblockUpdateService(
                settings: settings,
                io: .live(adblock: adblockService, bee: BeeAPIClient())
            ))
            self._tabStore = State(wrappedValue: TabStore(
                context: container.mainContext,
                historyStore: history,
                faviconStore: favicons,
                ensResolver: core.names,
                settings: settings,
                services: core.pages,
                adblock: adblockService,
                ipfs: ipfsInstance
            ))
        } catch {
            fatalError("Failed to create SwiftData ModelContainer: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            TabsRoot()
                .environment(swarm)
                .environment(ipfs)
                .environment(myotis)
                .environment(radicle)
                .environment(radicleSeedTracker)
                .environment(settings)
                .environment(tabStore)
                .environment(historyStore)
                .environment(bookmarkStore)
                .environment(faviconStore)
                .environment(core)
                .environment(core.names)
                .environment(core.wallet)
                .environment(core.oldApp)
                .environment(core.payments)
                .environment(core.sites)
                .environment(core.pairedBrowser)
                .environment(core.nodes)
                .environment(core.swarmSites)
                .environment(core.publisher)
                .environment(core.radicleSites)
                .environment(chainStore)
                .environment(walletBalances)
                .environment(beeReadiness)
                .environment(stampService)
                .environment(storageFunding)
                .environment(beeWalletInfo)
                .environment(adblock)
                .environment(adblockUpdate)
                // URLs from outside: the phone-signing pairing link
                // (`freedom://…#openlv://…`; universal links on the bridge
                // origin once an AASA file + the Associated Domains
                // entitlement land), and any page the browser can show —
                // a link tapped in another app, or http(s) once Freedom is
                // the default browser — which opens in a new tab.
                .onOpenURL { url in
                    switch IncomingLink.classify(url) {
                    case .openLV(let uri):
                        Task { try? await core.pairedBrowser.start(uri: uri) }
                    case .page(let browserURL):
                        tabStore.openFromOutside(browserURL)
                    case .payment(let url):
                        // ContentView turns it into the Send form once it is up.
                        tabStore.pendingEthereumURI = url
                        tabStore.externalOpenToken += 1
                    case .unsupported:
                        break
                    }
                }
                .modelContainer(modelContainer)
                .task { core.start() }
                .task { startIpfsIfNeeded() }
                .task { startMyotisIfNeeded() }
                .task { await debugResolveIfRequested() }
                .task { await debugAccountIfRequested() }
                .task { await debugOpenURLIfRequested() }
                .task { await debugVaultIfRequested() }
                .task { beeReadiness.start() }
                .task { stampService.start() }
                .task { beeWalletInfo.start() }
                // Compile bundled rule lists once on launch. Cached compiles
                // (same identifier) finish in ms; cold compiles ~1s for the
                // largest shards. Off the main path so first frame isn't blocked.
                .task { await adblock.compileBundledIfNeeded() }
                // Check the Swarm feed for fresher lists. Delayed so the
                // embedded node has time to come up; a feed-unavailable
                // outcome doesn't burn the 6h window, so a slow node start
                // just means the foreground hook below retries. No-op until
                // the trust anchor is compiled in.
                .task {
                    try? await Task.sleep(for: .seconds(30))
                    await adblockUpdate.checkIfDue()
                }
                .onChange(of: swarm.status) { _, status in
                    // Earlier builds let the chunk cache grow far past
                    // what an iPhone can map; shrink it back once.
                    guard status == .running else { return }
                    Task { await SwarmCache.shrinkOversizedOnce(swarm: swarm) }
                }
                // Foreground retry: the 6h gate makes this a cheap no-op most
                // of the time, and it picks up checks the launch task missed
                // (node not up yet, app long-suspended).
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    Task { await adblockUpdate.checkIfDue() }
                    // Phase D (minimal): iOS froze every thread while
                    // suspended, so the node's sessions are silently dead
                    // on return. Re-dial the preferred seeds immediately
                    // instead of waiting for the node's own timeouts to
                    // notice; connect is idempotent for live sessions.
                    if settings.radicleNodeEnabled, radicle.status == .running {
                        Task {
                            await radicle.connectSeeds()
                            await radicle.refreshStatus()
                        }
                    }
                }
        }
    }

    /// Brings the Rust IPFS reader up, beside the other nodes.
    /// `IPFSNode.start` is fire-and-forget — actual gateway bringup happens
    /// on a detached task inside the wrapper.
    private func startIpfsIfNeeded() {
        guard settings.ipfsNodeEnabled else { return }
        guard ipfs.status == .idle else { return }
        let config = settings.ipfsConfig(dataDir: IPFSNode.defaultDataDir())
        ipfs.start(config)
    }

    /// Smoke-test hook (DEBUG builds only): `FREEDOM_DEBUG_RESOLVE=<name>`
    /// in the launch environment resolves that name once the mainnet
    /// light client reports ready (or after 90 s regardless) and logs the
    /// serving tier, so a simulator run can prove which tier answered
    /// without anyone typing into the URL bar
    /// (`log stream --predicate 'category == "DebugResolve"'`).
    private func debugResolveIfRequested() async {
        #if DEBUG
        guard let name = ProcessInfo.processInfo.environment["FREEDOM_DEBUG_RESOLVE"], !name.isEmpty else { return }
        let log = Logger(subsystem: "com.browser.Freedom", category: "DebugResolve")
        let deadline = Date().addingTimeInterval(90)
        while !myotis.isReady(chainId: MyotisNetwork.mainnet.chainId), Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // Six attempts, 30 s apart, caches swept between them: shows
        // whether a tier failure is a warm-up transient or persistent.
        for attempt in 1...6 {
            core.names.invalidate()
            let chain = myotis.chainStatus[1]
            log.notice("[debug-resolve] attempt \(attempt) \(name, privacy: .public) myotisReady=\(myotis.isReady(chainId: 1), privacy: .public) snapPeers=\(chain?.snapPeers ?? -1) serving=\(chain?.snapServingPeers ?? -1) head=\(chain?.executionBlockNumber ?? 0) finalized=\(chain?.finalizedBlockNumber ?? 0)")
            do {
                let content = try await core.names.resolveContent(name)
                log.notice("[debug-resolve] attempt \(attempt) → \(content.uri.absoluteString, privacy: .public) method=\(content.trust.method.rawValue, privacy: .public) level=\(String(describing: content.trust.level), privacy: .public)")
            } catch {
                log.notice("[debug-resolve] attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
            }
            try? await Task.sleep(nanoseconds: 30_000_000_000)
        }
        #endif
    }

    /// Smoke-test hook (DEBUG, simulator only): `FREEDOM_DEBUG_VAULT=import:<phrase>`
    /// makes the wallet from a phrase at launch when there is none, then says
    /// for a minute who the nodes run as (`log stream --predicate 'category == "DebugVault"'`).
    /// `FREEDOM_DEBUG_VAULT=wipe` deletes the wallet. Never on a device.
    private func debugVaultIfRequested() async {
        #if DEBUG && targetEnvironment(simulator)
        guard let raw = ProcessInfo.processInfo.environment["FREEDOM_DEBUG_VAULT"], !raw.isEmpty else { return }
        let log = Logger(subsystem: "com.browser.Freedom", category: "DebugVault")
        do {
            try await core.wallet.read()
            if raw == "wipe" {
                try await core.nodes.whileStopped { try await core.wallet.delete() }
                return log.notice("[debug-vault] deleted")
            }
            guard raw.hasPrefix("import:") else { return }
            if core.wallet.state == .none {
                _ = try await core.wallet.restore(phrase: String(raw.dropFirst("import:".count)), withCopy: false)
            }
            for tick in 1...30 {
                try? await Task.sleep(for: .seconds(2))
                log.notice("[debug-vault] t=\(tick * 2)s wallet=\(core.wallet.accounts.first?.address ?? "-", privacy: .public) swarm=\(swarm.status.rawValue, privacy: .public) \(core.nodes.swarmAddress ?? "not the wallet's", privacy: .public) radicle=\(radicle.identity?.did ?? "-", privacy: .public) wallet's=\(core.nodes.isRadicleTheWallets, privacy: .public)")
            }
        } catch {
            log.notice("[debug-vault] failed: \(error.localizedDescription, privacy: .public)")
        }
        #endif
    }

    /// Smoke-test hook (DEBUG builds only): `FREEDOM_DEBUG_ACCOUNT=<chainId>:<address>`
    /// issues a verified account read (balance + nonce, the wallet's
    /// Gnosis read) through the light client once that chain reports
    /// ready (or after 90 s regardless), six times 30 s apart, logging
    /// served/failed with the time taken — the Gnosis twin of the resolve
    /// hook, used to probe seed peers
    /// (`log stream --predicate 'category == "DebugAccount"'`).
    private func debugAccountIfRequested() async {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["FREEDOM_DEBUG_ACCOUNT"],
              let colon = raw.firstIndex(of: ":"), let chainId = UInt64(raw[..<colon])
        else { return }
        let address = String(raw[raw.index(after: colon)...])
        guard address.hasPrefix("0x"), address.count == 42 else { return }
        let log = Logger(subsystem: "com.browser.Freedom", category: "DebugAccount")
        let deadline = Date().addingTimeInterval(90)
        while !myotis.isReady(chainId: chainId), Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        for attempt in 1...6 {
            let chain = myotis.chainStatus[chainId]
            log.notice("[debug-account] attempt \(attempt) chain=\(chainId) ready=\(myotis.isReady(chainId: chainId), privacy: .public) snapPeers=\(chain?.snapPeers ?? -1) serving=\(chain?.snapServingPeers ?? -1) head=\(chain?.executionBlockNumber ?? 0)")
            let started = Date()
            let answer = await myotis.read(chainId: chainId, .account(address: address))
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            log.notice("[debug-account] attempt \(attempt) after \(ms)ms: \(answer ?? "not running", privacy: .public)")
            try? await Task.sleep(nanoseconds: 30_000_000_000)
        }
        #endif
    }

    /// Smoke-test hook (DEBUG builds only): `FREEDOM_DEBUG_OPEN_URL=<url>`
    /// navigates the active tab to the URL at launch and logs what the
    /// tab does with it for a minute — fetch, gate, trust, page title —
    /// so a simulator run can prove an onchain app (or any URL) loads
    /// end to end without anyone typing. If the navigation lands on an
    /// unverified-onchain gate, the hook continues past it once, which
    /// is exactly the tap a smoke tester would make
    /// (`log stream --predicate 'category == "DebugOpen"'`).
    private func debugOpenURLIfRequested() async {
        #if DEBUG
        guard let raw = ProcessInfo.processInfo.environment["FREEDOM_DEBUG_OPEN_URL"],
              let target = BrowserURL.parse(raw) else { return }
        let log = Logger(subsystem: "com.browser.Freedom", category: "DebugOpen")
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        log.notice("[debug-open] navigating to \(target.url.absoluteString, privacy: .public)")
        tabStore.navigateActive(to: target)
        var continued = false
        for tick in 1...30 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let tab = tabStore.activeTab else { continue }
            let gate: String
            switch tab.pendingGate {
            case .unverifiedOnchain(let document, _):
                gate = "unverifiedOnchain source=\(document.provenance.source) hash=\(document.provenance.htmlHash)"
            case .some(let other): gate = String(describing: other).prefix(60).description
            case nil: gate = "none"
            }
            let title = (try? await tab.webView.evaluateJavaScript("document.title") as? String) ?? ""
            let length = (try? await tab.webView.evaluateJavaScript("document.documentElement.outerHTML.length") as? Int) ?? 0
            log.notice("[debug-open] t=\(tick * 2)s status=\(String(describing: tab.ensStatus).prefix(80), privacy: .public) gate=\(gate, privacy: .public) url=\(tab.displayURL?.absoluteString ?? "-", privacy: .public) trust=\(tab.currentTrust.map { "\($0.method.rawValue)/\($0.level)" } ?? "-", privacy: .public) onchainHash=\(tab.currentOnchain?.htmlHash ?? "-", privacy: .public) title=\(title, privacy: .public) domLength=\(length)")
            if case .unverifiedOnchain = tab.pendingGate, !continued {
                continued = true
                log.notice("[debug-open] continuing past the unverified-onchain gate once")
                tab.continuePastGate()
            }
        }
        #endif
    }

    /// Brings the Myotis light client up alongside the other embedded
    /// nodes (mainnet + Gnosis). Fire-and-forget: engine creation and
    /// sync happen on a detached task inside the wrapper, and resolution
    /// falls back to Colibri/quorum until a chain reports ready.
    private func startMyotisIfNeeded() {
        // Never boot live P2P engines inside the unit-test host: tests
        // inject closure-seamed fakes, and two devp2p/libp2p engines
        // doing real sync in the background make the runner
        // nondeterministic (observed: heap-corruption aborts taking
        // unrelated tests down). Swarm/IPFS effectively skip in tests
        // via their config/keychain paths; Myotis needs the explicit
        // guard because it has no such accidental gate.
        guard NSClassFromString("XCTestCase") == nil else { return }
        let networks = settings.myotisEnabledNetworks
        guard !networks.isEmpty else { return }
        guard myotis.status == .idle else { return }
        myotis.start(networks: networks)
    }
}
