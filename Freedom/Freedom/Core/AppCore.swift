import CoreKit
import Foundation
import RadicleKit
import SwarmKit
import SwiftData

/// What a tab needs for its pages: the engine's providers, chain data for the
/// apps that live in contracts, and the Radicle node for `rad:`.
@MainActor
struct PageServices {
    let pages: CorePages
    let swarm: SwarmPages
    let radicle: RadiclePages
    let chains: any ChainAccess
    let chainStore: ChainStore
    let repositories: RadicleRepositories
}

/// The Radicle node, as a source of public repositories.
@MainActor
struct RadicleRepositories {
    let node: RadicleNode
    /// Why the node does nothing now, or nil if it does:
    /// `integration-disabled`, `node-stopped` or `node-not-ready`.
    let whyNot: () -> String?
}

/// The app's freedom-core engine, and all that shows or uses what it has.
@MainActor
@Observable
final class AppCore {
    let runtime: CoreRuntime
    let names: NameResolver
    let chains: CoreChain
    let wallet: PhoneWallet
    let oldApp: OldAppImport
    let sites: SiteConnections
    let payments: Payments
    let pairedBrowser: PairedBrowser
    let swarmSites: SwarmSites
    let publisher: SwarmPublisher
    let radicleSites: RadicleSites
    let nodes: WalletNodes
    let pages: PageServices

    /// A page wanted to publish, and something is missing for it: the user
    /// is shown what.
    var showsPublishingSetup = false

    /// What the parts want of those that come after them.
    private final class Later {
        weak var chains: CoreChain?
        weak var nodes: WalletNodes?
        weak var core: AppCore?
    }

    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// `whyNoStorage` is why a node that runs can't publish, or nil if it
    /// can.
    init(
        context: ModelContext, settings: SettingsStore, chainStore: ChainStore, myotis: any LightClient,
        swarm: SwarmNode, radicle: RadicleNode, fetches: RadicleSeedTracker, whyNoStorage: @escaping () -> String?
    ) {
        let later = Later()
        let setups = Derived { ChainSetup.all(in: chainStore, settings) }
        let corePages = CorePages(settings: .init(
            networks: {
                setups().map { setup in
                    .init(
                        id: setup.id, name: setup.name,
                        symbol: chainStore.chain(id: setup.id)?.nativeSymbol ?? "", isAvailable: setup.hasSource
                    )
                }
            },
            selected: { WalletDefaults.activeChain(in: chainStore).id },
            select: { WalletDefaults.setActiveChainID($0) },
            settle: { try await later.chains?.settle() }
        ))
        let subscriptions = SwarmSubscriptionRegistry(), parents = SwarmParents()
        let phase = { later.nodes?.swarmPhase ?? .comingUp }
        let swarmShell = SwarmShell(
            door: SwarmDoor(phase: phase, whyNotPublishing: {
                switch phase() {
                case .comingUp: "node-not-ready"
                case .off: "node-stopped"
                case .ready: whyNoStorage()
                }
            }),
            gateway: SwarmGateway(), parents: parents, unsubscribe: { await subscriptions.cancel($0) }
        )
        let stores = OldStores(context: context)
        let runtime = CoreRuntime.ofTheApp(
            CoreShell(settings: settings, myotis: myotis, prover: ColibriProver(chains: chainStore)),
            handlers: corePages.handlers.merging(swarmShell.handlers) { $1 }, hasOldApp: { stores.mayHaveAny }
        )
        corePages.use(runtime)
        self.runtime = runtime
        names = NameResolver(runtime: runtime, settings: settings, chains: chainStore, myotis: myotis)
        chains = CoreChain(runtime: runtime, setups: setups, myotis: myotis)
        later.chains = chains
        wallet = PhoneWallet(runtime: runtime)
        oldApp = OldAppImport(runtime: runtime, wallet: wallet, stores: stores)
        sites = SiteConnections(runtime: runtime, wallet: wallet, pages: corePages)
        payments = Payments(runtime: runtime, chains: chains, wallet: wallet)
        pairedBrowser = PairedBrowser(runtime: runtime, pages: corePages)
        nodes = WalletNodes(
            runtime: runtime, swarm: swarm, radicle: radicle, settings: settings,
            config: SwarmConfig(dataDir: SwarmNode.defaultDataDir(), rpcEndpoint: SwarmDefaults.pinnedGnosisRPC),
            look: { await WalletNodes.Holdings.ofTheNode(swarm) }
        )
        later.nodes = nodes

        swarmSites = SwarmSites(runtime: runtime, pages: corePages, subscriptions: subscriptions)
        publisher = SwarmPublisher(stores: SwarmStores(runtime: runtime), parents: parents)
        let manifests = SwarmManifestFile(names: names)
        let swarmPages = SwarmPages(
            runtime: runtime, pages: corePages, sites: swarmSites, wallet: wallet, parents: parents,
            subscriptions: subscriptions, readManifest: { try await manifests.read($0) },
            setUp: { _ in later.core?.showsPublishingSetup = true }
        )

        radicleSites = RadicleSites(runtime: runtime, pages: corePages)
        let repositories = RadicleRepositories(node: radicle) {
            guard settings.radicleNodeEnabled else { return "integration-disabled" }
            return switch radicle.status {
            case .running: nil
            case .starting: "node-not-ready"
            default: "node-stopped"
            }
        }
        let radiclePages = RadiclePages(
            pages: corePages, sites: radicleSites, node: radicle, fetches: fetches,
            whyNot: repositories.whyNot, whyNoRoom: { await RadicleStorage.refusalToSeed(rid: $0) }
        )
        fetches.onChange = { [weak radiclePages] in radiclePages?.fetching($0) }
        pages = PageServices(
            pages: corePages, swarm: swarmPages, radicle: radiclePages,
            chains: chains, chainStore: chainStore, repositories: repositories
        )
        later.core = self
        observers.append(NotificationCenter.default.addObserver(
            forName: .walletActiveChainChanged, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { corePages.networkChanged(to: WalletDefaults.activeChain(in: chainStore).id) }
        })
    }

    nonisolated deinit {}

    /// Opens the engine, for whoever shows what it has, and starts the nodes.
    func start() {
        nodes.settle()
        Task { try? await wallet.read() }
    }

    // MARK: - Where the app is

    func left() { runtime.left() }

    func returned() {
        runtime.returned()
        // A node that couldn't start may be able to now.
        nodes.settle()
    }
}
