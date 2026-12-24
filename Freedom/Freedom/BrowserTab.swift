import CoreKit
import Foundation
import IPFSKit
import Observation
import UIKit
import web3
import WebKit
import OSLog

private let tabLog = Logger(subsystem: "com.browser.Freedom", category: "BrowserTab")

@MainActor
@Observable
final class BrowserTab {
    enum ENSStatus: Equatable {
        case idle
        /// In-flight ENS resolution. `url` is the pseudo `ens://<name>`
        /// form that drives the address bar until WebKit takes over —
        /// stays the source of truth for `displayURL` while `url` is
        /// still the prior page's address (or nil on a cold tab).
        case resolving(name: String, url: URL)
        /// In-flight `html()` fetch for a contract-hosted app; `url` is
        /// the friendly `web3://…` form for the address bar.
        case fetchingOnchain(app: OnchainAppRef, url: URL)
        case failed(message: String)
    }

    enum BottomChromeMode {
        /// Pill bar floats over a full-bleed webview. Page content
        /// extends to the bottom edge of the screen; chrome is purely
        /// translucent overlay. Used for sites without prominent
        /// bottom UI (most pages).
        case overlay
        /// Webview is bounded above the pill bar; the chrome region
        /// gets a solid background. Used when the page declares its
        /// own fixed/sticky bottom nav so it stays tappable.
        case reserved
    }

    /// One page's look, as `extractThemeColor` and the bottom-chrome
    /// probe found it.
    struct PageSurface {
        var themeColor: UIColor?
        var bottomChromeMode: BottomChromeMode = .overlay
        var bottomNavColor: UIColor?
    }

    /// A gated navigation waiting for user consent. Rendered in place of
    /// the webview until the user continues (unverified only) or backs
    /// out (all gates). Conflict and anchorDisagreement are security
    /// signals with no continue option.
    enum Gate: Equatable {
        case unverifiedUntrusted(url: URL, trust: ENSTrust)
        case conflict(groups: [ENSConflictGroup], trust: ENSTrust)
        case anchorDisagreement(largestBucketSize: Int, total: Int, threshold: Int)
        /// Contract-hosted app whose `html()` only a public RPC vouched
        /// for. Holds the exact fetched bytes: "Continue once" runs
        /// these, never a fresh fetch (desktop PR #232).
        case unverifiedOnchain(document: OnchainAppDocument, url: URL)
        /// The name resolved on a transport other than the one the user
        /// typed or clicked. "Open on <resolved>://" re-navigates
        /// without the assertion.
        case codecMismatch(name: String, path: String, requested: ENSContentCodec, resolved: ENSContentCodec)
        /// Contract-hosted app whose `html()` the chain's endpoints
        /// disagreed about, with no verified tier to settle it. No
        /// continue: one of them is lying or the chain is mid-reorg.
        case conflictOnchain(document: OnchainAppDocument, url: URL)
    }

    let recordID: UUID

    var url: URL?
    var title: String = ""
    var progress: Double = 0
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isLoading: Bool = false
    /// True while the user is scrolling down the page — drives the
    /// Safari-style chrome shrink. Resets to false on scroll-up and
    /// near the top of the page (which also catches fresh navigations,
    /// since contentOffset jumps to 0 on every WebKit commit).
    var chromeIsCompact: Bool = false
    /// Color extracted from the page's `<meta name="theme-color">` (when
    /// present + parseable as hex). Drives the top-safe-area background
    /// behind the webview so a page like Apple's nav-bar-orange or
    /// GitHub's near-black extends seamlessly into the status bar
    /// region. `nil` falls back to the system background color.
    var themeColor: UIColor?
    /// Whether the page has a "real" fixed/sticky bottom UI (nav bar,
    /// tab bar, action bar). Drives the chrome's overlay-vs-reserved
    /// mode: in `.overlay`, our pill bar floats over a full-bleed
    /// webview (Safari's "Google.com" mode); in `.reserved`, the
    /// webview stops above the pill bar and the chrome region gets a
    /// solid theme-color background, so the page's bottom nav stays
    /// interactive (Safari's "Instagram" mode).
    var bottomChromeMode: BottomChromeMode = .overlay
    /// Background color sampled directly from the detected bottom-nav
    /// element. Preferred over `themeColor` for painting the chrome
    /// region in `.reserved` mode — gives a seamless visual edge with
    /// the page's nav above. `nil` falls back to `themeColor`, then
    /// system background.
    var bottomNavColor: UIColor?
    private(set) var hasNavigated: Bool = false

    var ensStatus: ENSStatus = .idle

    /// Trust metadata from the last ENS resolution or onchain-app
    /// fetch. The address-bar shield (M4.10) reads this; nil means the
    /// current page wasn't reached through either.
    var currentTrust: ENSTrust?

    /// Set while the page is a contract-hosted app: what the shield
    /// shows next to the trust (network, contract, document hash,
    /// source). Cleared when the webview leaves the `web3:` origin.
    var currentOnchain: OnchainAppProvenance?

    /// Non-nil when a navigation is blocked by an interstitial. The UI
    /// renders an ENSInterstitial in place of the webview; the gate is
    /// cleared by dismissGate() or continuePastGate().
    private(set) var pendingGate: Gate?
    /// Where the tab would go if the user lets it.
    private var gatedURL: URL?

    /// The URL whose origin the provider bridges act for: the page WebKit
    /// reports, or nil while an ENS name or onchain app is resolving.
    fileprivate var bridgePageURL: URL? {
        switch ensStatus {
        case .resolving, .fetchingOnchain: return nil
        case .idle, .failed: return url
        }
    }

    /// Whose document hears of events.
    var listener: OriginIdentity? { bridgeGate.listener }

    /// URL the UI presents. During the in-flight resolve phase the
    /// pseudo `ens://<name>` form carried on `.resolving` keeps the
    /// address bar locked on the user-typed name; once resolution
    /// hands off to WebKit, `url` (now `<codec>://name/`) is what the
    /// address bar shows, matching desktop Freedom's resolved-transport
    /// display.
    var displayURL: URL? {
        switch ensStatus {
        case .resolving(_, let pending), .fetchingOnchain(_, let pending): return pending
        case .idle, .failed: return url.map(Self.presented)
        }
    }

    /// What the address bar names: the page, or the one the user is asked
    /// about. The page behind the question goes on under its own address, so
    /// this is never the origin anything acts for.
    var addressURL: URL? { pendingGate == nil ? displayURL : gatedURL.map(Self.presented) }

    /// The user-facing form of a URL WebKit reports: a canonical
    /// `web3://<addr>.eip155-<n>/` origin reads as `web3://<addr>[:<n>]/`
    /// in the address bar, history and bookmarks; everything else is
    /// itself.
    static func presented(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == OnchainAppRef.scheme,
              let (app, tail) = OnchainAppRef.parse(url) else { return url }
        return app.displayURL(tail: tail)
    }

    /// Parked approval. The bridge awaits `ApprovalResolver`; the sheet
    /// presents via ContentView. Call `resolvePendingApproval` from any
    /// dismissal path (tab close, swipe) so the resolver fires exactly once
    /// — `ApprovalResolver` is the fire-once guard.
    var pendingEthereumApproval: ApprovalRequest?
    var pendingSwarmApproval: ApprovalRequest?
    var pendingRadicleApproval: ApprovalRequest?
    /// A site permission prompt parked on this tab (camera, microphone,
    /// motion). One at a time; later requests queue behind it.
    var pendingPermissionRequest: SitePermissionRequest?
    /// Private tab (see `TabRecord.isPrivate`).
    let isPrivate: Bool
    /// Site permission decisions: the profile store, or, for a private
    /// tab, an in-memory store that dies with the tab — decisions made
    /// here are never remembered and never touch the normal profile's.
    @ObservationIgnored private let sitePermissions: SitePermissionStore
    /// Set by TabStore: open `url` in a new tab, in front or behind.
    @ObservationIgnored var onOpenInNewTab: ((URL, _ background: Bool) -> Void)?
    /// The page's current text selection (relayed by the touch script).
    @ObservationIgnored var lastSelection = ""
    /// Host the installed scriptlet script was built for, so a server
    /// redirect to another host can swap it before the document commits.
    @ObservationIgnored private var scriptletHost: String?
    @ObservationIgnored private let selectionRelay = SelectionRelay()
    /// The system find navigator is showing: the bottom chrome steps
    /// aside so the navigator takes the address bar's place (Safari).
    var isFinding = false
    @ObservationIgnored private var findWatchTask: Task<Void, Never>?
    @ObservationIgnored private var permissionQueue: [SitePermissionRequest] = []

    /// WebKit asked on behalf of `origin`. Remembered decisions and
    /// run-scoped embargoes answer without a prompt; otherwise the request
    /// is parked for the prompt under the address bar. Desktop parity:
    /// dismissing denies once without recording; three dismissals in a
    /// row embargo the site + permission for this run.
    /// The page's origin and the store its permission decisions live in
    /// (a private tab's own ephemeral store, else the shared one) — what
    /// the address bar lists and lets the user revoke.
    var permissionContext: SitePermissionContext? {
        guard pendingGate == nil, let origin = (url ?? displayURL).flatMap(SitePermissionStore.origin(for:)) else { return nil }
        // Private tabs get no window.swarm, so no Swarm section either.
        let swarmOrigin = isPrivate ? nil : OriginIdentity.from(displayURL: displayURL)
            .flatMap { $0.isEligibleForSwarm ? $0.key : nil }
        return SitePermissionContext(origin: origin, store: sitePermissions, swarmOrigin: swarmOrigin)
    }

    func requestSitePermission(
        origin: String?, kinds: [SitePermissionKind], detail: String? = nil,
        decide: @escaping (SitePermissionDecision) -> Void
    ) {
        guard let origin, !kinds.isEmpty else { decide(.block); return }
        let store = sitePermissions
        if let settled = store.settled(origin: origin, kinds: kinds) {
            decide(settled)
            return
        }
        var answered = false
        let request = SitePermissionRequest(origin: origin, kinds: kinds, detail: detail) { [weak self] answer, remember in
            guard !answered else { return }
            answered = true
            switch answer {
            case .allow:
                store.noteAnswered(origin: origin, kinds: kinds)
                if remember { store.remember(origin: origin, kinds: kinds, decision: .allow) }
                decide(.allow)
            case .block:
                store.noteAnswered(origin: origin, kinds: kinds)
                if remember { store.remember(origin: origin, kinds: kinds, decision: .block) }
                decide(.block)
            case .dismiss:
                store.noteDismissal(origin: origin, kinds: kinds)
                decide(.block)
            }
            self?.advancePermissionQueue()
        }
        if pendingPermissionRequest == nil {
            pendingPermissionRequest = request
        } else {
            permissionQueue.append(request)
        }
    }

    /// A link the browser cannot show (mailto:, tel:, magnet:, an app
    /// scheme): ask the current site's consent, then hand it to the
    /// system. Remembered per site like the other permissions.
    func requestExternalOpen(_ url: URL) {
        let origin = webView.url.flatMap(SitePermissionStore.origin(for:)) ?? displayURL.flatMap(SitePermissionStore.origin(for:))
        requestSitePermission(origin: origin, kinds: [.externalApps], detail: ExternalLinks.appName(for: url)) { decision in
            guard decision == .allow else { return }
            UIApplication.shared.open(url, options: [:]) { opened in
                if !opened { tabLog.notice("[external] nothing handles \(url.scheme ?? "?", privacy: .public)") }
            }
        }
    }

    private func advancePermissionQueue() {
        pendingPermissionRequest = permissionQueue.isEmpty ? nil : permissionQueue.removeFirst()
    }

    /// The page navigated away: withdraw its prompts (denied, nothing
    /// recorded, no dismissal counted — the user never saw them).
    func cancelPermissionPrompts() {
        let parked = [pendingPermissionRequest].compactMap { $0 } + permissionQueue
        permissionQueue = []
        pendingPermissionRequest = nil
        // Deliver the denial without re-entering the queue.
        for request in parked { request.respond(.block, false) }
    }

    func resolvePendingApproval(_ decision: ApprovalRequest.Decision) {
        let pending = pendingEthereumApproval
        pendingEthereumApproval = nil
        pending?.decide(decision)
    }

    func resolvePendingSwarmApproval(_ decision: ApprovalRequest.Decision) {
        let pending = pendingSwarmApproval
        pendingSwarmApproval = nil
        pending?.decide(decision)
    }

    func resolvePendingRadicleApproval(_ decision: ApprovalRequest.Decision) {
        let pending = pendingRadicleApproval
        pendingRadicleApproval = nil
        pending?.decide(decision)
    }

    // The WKWebView is stored, not lazy or computed, because SwiftUI's
    // UIViewRepresentable vends it via `tab.webView` every time the
    // representable is materialized — which happens when the view tree
    // flips between HomePage and BrowserWebView. A single persistent
    // instance keeps navigation state and the bzz scheme handler alive
    // across those flips.
    let webView: WKWebView

    /// Called when a navigation commits successfully (WKNavigationDelegate
    /// didFinish). Used by TabStore to feed the history store.
    var onNavigationFinish: ((URL, String) -> Void)?

    /// Top-level path of the in-flight ipfs/ipns navigation, mirrored
    /// from `ipfsNavContext.topLevelPath` as observable state so
    /// SwiftUI views (URL pill) re-render when a navigation starts
    /// or ends. `IpfsNavContext` itself stays non-`@Observable`
    /// because `IpfsSchemeHandler` mutates its `rootRequestID` on
    /// the URLSession delegate path — a hot per-subresource path
    /// that shouldn't fan out SwiftUI invalidations. This mirror
    /// keeps view tracking bounded to actual navigation
    /// transitions on `BrowserTab` itself.
    private(set) var activeIpfsTopLevelPath: String?

    /// What the page was opened by. The scheme handlers serve the page from
    /// the same answer `currentTrust` is about.
    @ObservationIgnored fileprivate let pageName: PageName
    /// The visit `pendingGate` waits with: one to load if the user wants it,
    /// or that of a page that came back, with the gate over it.
    @ObservationIgnored private var gatedVisit: PageName.Visit?
    private var isGateOverPage: Bool { gatedVisit != nil && gatedVisit === pageName.visit }
    /// Who asked for what is looked up: the user, or a page by script.
    @ObservationIgnored private var isUsers = true
    /// Whether the user has touched the page since they asked for another
    /// one, or were asked something.
    @ObservationIgnored private var isTouched = false
    /// What the user asked for, until WebKit has its first bytes.
    private struct Errand {
        let url: URL
        let visit: PageName.Visit?
        let navigation: WKNavigation?
        /// How often it was asked for.
        let count: Int
        /// When WebKit let go of it, for something the page wants.
        var isLost: ContinuousClock.Instant?
    }
    @ObservationIgnored private var errand: Errand?
    /// The names that led to where the tab is going, by the websites they
    /// have. No page has come between them.
    @ObservationIgnored private var ledBy: [String] = []
    /// Back or Forward, until WebKit comes to it.
    private enum Step {
        case asked
        /// The user has asked for something else since.
        case overtaken
    }
    @ObservationIgnored private var step: Step?
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let adblock: AdblockService
    @ObservationIgnored private let ipfs: IPFSNode
    /// Shared with the tab's two `IpfsSchemeHandler` instances. Tracks
    /// the current top-level `ipfs://`/`ipns://` navigation so the
    /// scheme handler can stamp correlation headers and the Rust
    /// gateway can group subresource progress under the parent.
    @ObservationIgnored private let ipfsNavContext = IpfsNavContext()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var lastScrollY: CGFloat = 0
    @ObservationIgnored private var bottomChromeProbeTask: Task<Void, Never>?
    /// Each history entry's look, so a page restored by Back, Forward
    /// (or a swipe) or a reload gets it back the moment it commits.
    /// Holding the item keeps its identifier from being reused; entries
    /// that left the history are pruned in `rememberSurface`.
    @ObservationIgnored private var rememberedSurfaces: [ObjectIdentifier: (item: WKBackForwardListItem, surface: PageSurface)] = [:]
    /// Bumped on every commit, so a theme-color answer from the page
    /// before can't land on the next one.
    @ObservationIgnored private var surfaceGeneration = 0
    /// The history entry of the page on screen; its look is recorded
    /// against it. (`currentItem` moves as soon as Back or Forward
    /// starts, while the page being left is still on screen.)
    @ObservationIgnored private var committedItem: WKBackForwardListItem?
    @ObservationIgnored private let navDelegate = NavDelegate()
    /// Serves staged contract-hosted documents under their `web3:`
    /// origin. Nil for popup tabs, whose configuration inherits the
    /// opener's handlers and can't register another.
    @ObservationIgnored private let web3Handler: Web3SchemeHandler?
    @ObservationIgnored private let onchainLoader: OnchainAppLoader
    /// The chain the current onchain app is pinned to; read by the
    /// tab's `RPCRouter` ahead of the wallet's global active chain.
    @ObservationIgnored let chainPin = OnchainChainPin()
    @ObservationIgnored private let uiDelegate = UIDelegate()
    /// TabStore's seam for adopting `window.open` / `target="_blank"`
    /// popups: given the configuration WebKit provides, create + activate
    /// a new tab and return its web view. Unset → WebKit gets nil and
    /// `window.open` returns null in the page (the pre-M-tabs behavior).
    @ObservationIgnored var onCreatePopup: ((WKWebViewConfiguration) -> WKWebView?)?
    /// `window.close()` from a script-opened page — close this tab.
    @ObservationIgnored var onRequestClose: (() -> Void)?
    /// Set by TabStore: an `ethereum:` link (EIP-681) the page asked to
    /// open. Never a page load — the wallet's Send form, prefilled.
    @ObservationIgnored var onEthereumURI: ((URL) -> Void)?
    @ObservationIgnored private var activeResolveTask: Task<Void, Never>?
    @ObservationIgnored private let contentController: WKUserContentController
    /// Which page messages the provider bridges act on, and which document
    /// a reply may still reach (top frame, current page, current document).
    @ObservationIgnored let bridgeGate = BridgePageGate()
    @ObservationIgnored fileprivate var walletBridge: EthereumBridge?
    @ObservationIgnored fileprivate var swarmBridge: SwarmBridge?
    @ObservationIgnored fileprivate var radicleBridge: RadicleBridge?
    /// Live preload task ID for the current ipfs/ipns navigation, if
    /// any. Cancelled and re-issued on every committed top-level
    /// navigation; cleared on failure.
    @ObservationIgnored private var activePreloadID: UInt64 = 0

    init(
        recordID: UUID = UUID(),
        isPrivate: Bool = false,
        popupConfiguration: WKWebViewConfiguration? = nil,
        ensResolver: any ENSResolving,
        settings: SettingsStore,
        wallet: WalletServices,
        swarm: SwarmServices,
        radicle: RadicleServices,
        adblock: AdblockService,
        ipfs: IPFSNode
    ) {
        self.recordID = recordID
        self.isPrivate = isPrivate
        self.sitePermissions = isPrivate ? SitePermissionStore(ephemeral: true) : .shared
        self.pageName = PageName(resolver: ensResolver)
        self.settings = settings
        self.adblock = adblock
        self.ipfs = ipfs
        self.onchainLoader = OnchainAppLoader(registry: wallet.chainRegistry, chainStore: wallet.chainStore)
        let config: WKWebViewConfiguration
        if let popupConfiguration {
            // WebKit-initiated popup (window.open / target=_blank): the
            // returned web view MUST be created with the configuration
            // WebKit hands to createWebViewWith — it carries the opener's
            // process pool and scheme handlers (bzz/ipfs/ipns), so the
            // popup keeps resolving decentralized schemes; re-registering
            // a handler for an already-registered scheme would throw.
            // Caveat: the inherited ipfs/ipns handlers stamp the OPENER's
            // nav context — correlation-only, and bzz popups (the actual
            // window.open users today) are unaffected.
            config = popupConfiguration
            self.web3Handler = nil
        } else {
            config = WKWebViewConfiguration()
            // Private: a unique in-memory data store — cookies, logins,
            // caches and site data evaporate with the tab (desktop's
            // `private-<uuid>` partition).
            if isPrivate { config.websiteDataStore = .nonPersistent() }
            config.setURLSchemeHandler(BzzSchemeHandler(ensResolver: ensResolver), forURLScheme: "bzz")
            // Contract-hosted apps (ERC-8244). The handler only serves
            // what this tab staged after fetching + gating.
            let web3 = Web3SchemeHandler()
            config.setURLSchemeHandler(web3, forURLScheme: OnchainAppRef.scheme)
            self.web3Handler = web3
            // One handler instance per scheme — WKWebKit requires distinct
            // objects per scheme registration even when the implementation
            // is the same. Both schemes resolve through the same Rust
            // gateway, but each gets its own handler instance.
            config.setURLSchemeHandler(
                IpfsSchemeHandler(
                    node: ipfs,
                    ensResolver: ensResolver,
                    navContext: ipfsNavContext
                ),
                forURLScheme: "ipfs"
            )
            config.setURLSchemeHandler(
                IpfsSchemeHandler(
                    node: ipfs,
                    ensResolver: ensResolver,
                    navContext: ipfsNavContext
                ),
                forURLScheme: "ipns"
            )
            // Read path for Radicle: pages fetch('rad:<rid>/…') public
            // repo data from the embedded node's storage — actions go
            // through the consented window.radicle provider instead.
            config.setURLSchemeHandler(
                RadSchemeHandler(services: radicle),
                forURLScheme: "rad"
            )
        }
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        // iOS defaults this to false, which silently voids window.open
        // OUTSIDE a direct tap — dapps that resolve/decrypt something
        // async before opening (ddrive's open-document flow) got null and
        // fell back to same-tab navigation. Desktop Freedom (Electron)
        // permits gesture-less opens; match it. Popup spam from arbitrary
        // pages is the accepted trade-off, same as desktop.
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Always a FRESH content controller — for a popup the inherited one
        // belongs to the opener tab's bridges (its script-message handlers
        // route approvals/subscriptions to that tab, and re-adding handlers
        // under the same names would crash). Swapping it before the web
        // view is created gives this tab its own bridge identity; the
        // provider user scripts are re-injected by the bridges below.
        let contentController = WKUserContentController()
        config.userContentController = contentController
        self.contentController = contentController
        // Adblock rule lists are attached BEFORE the webview is created so
        // they apply to the very first navigation. No-op until the service
        // has finished compiling — early tabs created during cold launch
        // miss the first page's blocking, which is acceptable since the
        // compile is sub-second once warm.
        adblock.attach(to: contentController)
        let freedomWebView = FreedomWebView(frame: .zero, configuration: config)
        self.webView = freedomWebView
        // Find in page: the system find navigator (highlights, next /
        // previous, Done), entered from the address bar's "On This Page"
        // row — Safari's flow, desktop's Cmd+F bar.
        self.webView.isFindInteractionEnabled = true
        // Swipe from the left edge for Back, from the right edge for
        // Forward, as in Safari (the zoom transition's own edge swipe is
        // turned off in TabsRoot). History traversal still passes the
        // navigation delegate's `.backForward` path, so ENS names are
        // re-verified exactly as with the buttons.
        self.webView.allowsBackForwardNavigationGestures = true
        pageName.show(in: self.webView)
        self.webView.navigationDelegate = navDelegate
        navDelegate.owner = self
        self.webView.uiDelegate = uiDelegate
        uiDelegate.owner = self
        // Context menus: selection relay + "Search <Engine> for …" on the
        // edit menu; the touch script goes in with the other user scripts.
        selectionRelay.owner = self
        contentController.add(selectionRelay, name: ContextMenuSupport.selectionHandlerName)
        freedomWebView.onWindowChange = { [weak self] in self?.tabShown() }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.tabShown() }
        }
        freedomWebView.searchMenuTitle = { [weak self] in
            guard let self else { return nil }
            let engine = SearchEngine.resolve(
                providerID: settings.searchProvider, customName: settings.customSearchName,
                customTemplate: settings.customSearchTemplate
            ).label
            return ContextMenuSupport.selectionMenuTitle(engine: engine, selection: lastSelection)
        }
        freedomWebView.onTouch = { [weak self] in self?.isTouched = true }
        freedomWebView.onSearchSelection = { [weak self] in
            guard let self,
                  let url = SearchEngine.buildURL(
                      query: lastSelection, providerID: settings.searchProvider,
                      customName: settings.customSearchName, customTemplate: settings.customSearchTemplate
                  )
            else { return }
            onOpenInNewTab?(url, false)
        }
        // A popup's first navigation is driven by WEBKIT, not by
        // navigate(to:) — which is the only place hasNavigated normally
        // flips. ContentView mounts the web view only when hasNavigated is
        // true, and WebKit won't render (or progress) a popup whose web
        // view never joins the view hierarchy: the tab showed HomePage
        // with the right URL in the pill until a manual reload routed
        // through navigate(). Popups have navigated by definition.
        if popupConfiguration != nil {
            hasNavigated = true
        }

        // Active chain read live so a wallet-UI chain switch is picked up
        // by dapp reads without rebuilding the router. An onchain app's
        // pinned chain wins over it (`chainPin`).
        let chainStore = wallet.chainStore
        let pin = chainPin
        // Identity and wallet are persistent by design, so a private tab
        // gets none of the page-facing providers: no window.ethereum /
        // window.swarm / window.radicle, nothing announces (desktop parity).
        // The bridges act for the committed page only: not while an ENS name
        // or onchain app is still resolving (the address bar then names a
        // site whose document doesn't exist yet) — see `BridgePageGate`.
        bridgeGate.pageURL = { [weak self] in self?.bridgePageURL }
        if !isPrivate {
        let router = RPCRouter(
            registry: wallet.chainRegistry,
            permissionStore: wallet.permissionStore,
            activeChain: { WalletDefaults.activeChain(in: chainStore) },
            pinnedChain: { pin.chainID.flatMap { chainStore.chain(id: $0) } }
        )
        self.walletBridge = EthereumBridge(
            tab: self,
            router: router,
            contentController: contentController,
            services: wallet
        )

        let swarmRouter = SwarmRouter(
            isConnected: { swarm.permissionStore.isConnected($0) },
            listFeedsForOrigin: { origin in
                swarm.feedStore.all(forOrigin: origin).map(\.asListFeedsRow)
            },
            nodeFailureReason: swarm.nodeFailureReason,
            feedOwner: { origin, name in
                swarm.feedStore.lookup(origin: origin, name: name)?.owner
            },
            readFeed: { owner, topic, index in
                // SWIP §"Exact-Match Feed Reads": entries are read by their
                // SOC address; a latest read takes only the index from the
                // node's lookup (whose body, for a reference entry, is the
                // content it points to, not the entry).
                let reader = SwarmFeedReader.live(bee: swarm.bee)
                do {
                    let entry = if let index {
                        try await reader.read(owner: owner, topic: topic, index: index)
                    } else {
                        try await reader.readLatest(owner: owner, topic: topic)
                    }
                    return SwarmRouter.FeedRead(
                        payload: entry.payload, index: entry.index, nextIndex: entry.nextIndex
                    )
                } catch SwarmFeedReader.ReadError.notFound {
                    throw SwarmRouter.FeedReadError.notFound
                } catch BeeAPIClient.Error.notRunning {
                    throw SwarmRouter.FeedReadError.unreachable
                }
            },
            readChunkRaw: { reference in
                do {
                    return try await swarm.bee.getChunk(reference: reference)
                } catch BeeAPIClient.Error.notFound {
                    throw SwarmRouter.ChunkReadError.notFound
                } catch BeeAPIClient.Error.notRunning {
                    throw SwarmRouter.ChunkReadError.unreachable
                }
            },
            readBytes: { reference in
                do {
                    return try await swarm.bee.downloadBytes(reference: reference)
                } catch BeeAPIClient.Error.notFound {
                    throw SwarmRouter.ChunkReadError.notFound
                } catch BeeAPIClient.Error.notRunning {
                    throw SwarmRouter.ChunkReadError.unreachable
                }
            },
            readBudget: swarm.readBudget
        )
        self.swarmBridge = SwarmBridge(
            tab: self,
            router: swarmRouter,
            contentController: contentController,
            services: swarm
        )

        self.radicleBridge = RadicleBridge(
            tab: self,
            contentController: contentController,
            services: radicle
        )
        }

        observeWebView()
        installPullToRefresh()
    }

    /// Single coordination point for per-navigation preload reinstall.
    /// `removeAllUserScripts()` is called once, then each bridge
    /// reinstalls its own — preserves both `window.ethereum` and
    /// `window.swarm` on every navigation, with the wallet bridge
    /// regenerating its EIP-6963 UUID along the way.
    fileprivate func reinstallPreloads() {
        installUserScripts()
        lastSelection = ""
        swarmBridge?.documentWillChange()
    }

    /// Every document-start script for the page about to load. WebKit has
    /// no per-script removal, so it's all or nothing.
    private func installUserScripts() {
        contentController.removeAllUserScripts()
        walletBridge?.installUserScript()
        swarmBridge?.installUserScript()
        radicleBridge?.installUserScript()
        installContextMenuScript()
        installScriptlets()
    }

    /// uBlock-style scriptlets for the destination (top frame only; the
    /// provisional URL is already the target here). They must run before
    /// the page's own scripts, hence a document-start user script in the
    /// page's world.
    private func installScriptlets() {
        let url = webView.url
        scriptletHost = url?.host?.lowercased()
        guard let source = adblock.scriptletSource(for: url) else { return }
        contentController.addUserScript(WKUserScript(
            source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true
        ))
    }

    /// A server redirect moved the provisional load to another host: its
    /// scriptlets, not the first host's.
    fileprivate func refreshScriptletsAfterRedirect() {
        guard webView.url?.host?.lowercased() != scriptletHost else { return }
        installUserScripts()
    }

    private func installContextMenuScript() {
        contentController.addUserScript(WKUserScript(
            source: ContextMenuSupport.touchScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false
        ))
    }

    // MARK: - Context menu actions

    /// The element under the last touch, as the touch script recorded it.
    func touchedElement() async -> ContextMenuSupport.TouchedElement {
        let value = try? await webView.evaluateJavaScript(ContextMenuSupport.touchQuery)
        return ContextMenuSupport.TouchedElement.parse(value)
    }

    func copyToPasteboard(_ url: URL) {
        UIPasteboard.general.url = url
        UIPasteboard.general.string = url.absoluteString
    }

    func share(_ url: URL) {
        guard let presenter = webView.window?.rootViewController?.topMostPresented else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = webView
        presenter.present(sheet, animated: true)
    }

    /// Fetch a web image and add it to Photos (needs the photo-library
    /// add permission; iOS prompts on first use).
    func saveImage(_ url: URL) {
        guard ContextMenuSupport.canSaveImage(url) else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = UIImage(data: data) else { return }
            UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
        }
    }

    private func installPullToRefresh() {
        let control = UIRefreshControl()
        control.addAction(UIAction { [weak self] _ in
            self?.reload()
        }, for: .valueChanged)
        webView.scrollView.refreshControl = control
    }

    private func endRefreshing() {
        webView.scrollView.refreshControl?.endRefreshing()
    }

    deinit {
        observations.forEach { $0.invalidate() }
        bottomChromeProbeTask?.cancel()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    /// Desktop parity: a main-frame response the web view cannot render,
    /// or one served as an attachment, is a download. Sub-frame responses
    /// are left to WebKit (an undisplayable iframe is not a download).
    static func shouldDownload(_ response: WKNavigationResponse) -> Bool {
        guard response.isForMainFrame else { return false }
        return shouldDownload(
            canShowMIMEType: response.canShowMIMEType,
            contentDisposition: (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        )
    }

    static func shouldDownload(canShowMIMEType: Bool, contentDisposition: String?) -> Bool {
        if !canShowMIMEType { return true }
        guard let disposition = contentDisposition?.lowercased() else { return false }
        return disposition.hasPrefix("attachment")
    }

    /// WebKit is about to put another page in place of the one that is
    /// shown, which isn't where Back or Forward lead.
    fileprivate func pageGoes(to url: URL) {
        if expectingErrorPageLoad {
            pageName.goesElsewhere()
        } else {
            // What comes last goes first.
            if !isOwn(url), errand?.url.isWritten(like: url) != true { errand = nil }
            if isLookingUp { drop() }
            pageName.goes(to: url)
        }
        showVerdict()
    }

    /// WebKit looks for a place in the page it has, and says so when the tab
    /// asked for that.
    fileprivate func pageStays(for url: URL) {
        // Here too. WebKit lets go of what it had begun to load.
        if !isOwn(url), isLookingUp { drop() }
        errand = nil
        guard let visit = pageName.stays(for: url) else {
            judgePage()
            showVerdict()
            return
        }
        showVerdict()
        Task { [weak self] in
            // Until WebKit is there. It doesn't say when.
            _ = try? await self?.webView.evaluateJavaScript("0", contentWorld: .defaultClient)
            guard self?.pageName.visit === visit else { return }
            self?.judgePage()
        }
    }

    /// Whether WebKit won't load `url`, but look for its fragment in the page
    /// it has: a link to `#section`, or an address with one. To go through
    /// the name again would lose the scroll position and all a script did.
    fileprivate func isInPage(_ url: URL, _ action: WKNavigationAction) -> Bool {
        guard action.navigationType != .reload, action.navigationType != .backForward,
              action.request.httpMethod == "GET", url.fragment != nil,
              let current = webView.backForwardList.currentItem?.url else { return false }
        // The address the page has already is loaded again if the tab asks.
        if url == current, pageName.isAhead(url) { return false }
        // As it is written: "/a/" is another page than "/a".
        func page(_ url: URL) -> Substring { url.absoluteString.prefix { $0 != "#" } }
        return page(url) == page(current)
    }

    /// Whether the page may not go to where `action` leads. What the user has
    /// asked for comes first, until WebKit has it, and so does what they are
    /// asked: a page goes nowhere by itself while they wait. If they have
    /// touched it since, a link they tap on, or a swipe, is what they want.
    fileprivate func refuses(_ action: WKNavigationAction, _ url: URL) -> Bool {
        if expectingErrorPageLoad { return false }
        let type = action.navigationType
        if type == .backForward {
            defer { step = nil }
            if step == .asked { return false }
            // They have asked for something else since.
            if step == .overtaken { return true }
        }
        if pageName.isPast(url, goesBack: type == .backForward) { return true }
        if hasTouched, [.linkActivated, .formSubmitted, .formResubmitted, .backForward].contains(type) { return false }
        // It has got in the way too often. As in Safari, it then has its way.
        if let errand, errand.isLost != nil, errand.count > 3 { self.errand = nil }
        return pendingGate != nil || isUsers && isLookingUp || errand != nil && !isErrand(action, url)
    }

    /// Whether WebKit asks about what the user asked for, or where that was
    /// redirected to, rather than about what the page wants.
    private func isErrand(_ action: WKNavigationAction, _ url: URL) -> Bool {
        guard let errand else { return false }
        if let isLost = errand.isLost { return isLost.duration(to: .now) > .seconds(1) }
        guard action.navigationType == .other else { return false }
        if isOwn(url) || errand.url.isWritten(like: url) { return true }
        // WebKit doesn't say what is a redirect. By now its address is the
        // tab's, but that is only known of these versions. In doubt it is
        // one, and as in Safari the page can take a web address's place.
        if #available(iOS 26.3, *) { return false }
        return ["http", "https"].contains(errand.url.scheme?.lowercased())
    }

    /// Whether what the page does now can be the user's doing. Who uses it
    /// by VoiceOver or a switch doesn't touch it.
    private var hasTouched: Bool {
        isTouched || UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    }

    /// Whether the tab itself has WebKit load `url`.
    private func isOwn(_ url: URL) -> Bool {
        pageName.isAhead(url) || errand.map { $0.isLost == nil && webView.url == url } == true
    }

    /// The page wanted something in between, and WebKit has already let go of
    /// what the user asked for.
    fileprivate func resume() {
        guard let errand, errand.isLost != nil else { return }
        clearGate()
        loadInWebView(errand.url, errand.visit, count: errand.count + 1)
    }

    private var isLookingUp: Bool {
        switch ensStatus {
        case .resolving, .fetchingOnchain: true
        case .idle, .failed: false
        }
    }

    /// Whether the tab waits for an answer of its own, or asks the user
    /// something. That comes before all there is to say about the page.
    private var isAsking: Bool { pendingGate != nil || isLookingUp }

    /// The tab looks nothing up any more, and has nothing to ask.
    private func drop() {
        activeResolveTask?.cancel()
        clearGate()
        ensStatus = .idle
        ledBy = []
    }

    /// Back or Forward (desktop #86). A page that was opened by a name keeps
    /// its place in the history, but not the verdict of the first visit: the
    /// name is looked up again under the current settings, and once the page
    /// and the answer are both there, `judgePage` says what follows.
    fileprivate func pageGoesBack(to url: URL) {
        drop()
        errand = nil
        defer { showVerdict() }
        guard let name = pageName.name(returningTo: url, in: webView) ?? BrowserURL.classify(url)?.name else {
            return pageName.goesElsewhere()
        }
        hasNavigated = true
        let visit = pageName.lookUp(name)
        pageName.goesBack(to: visit, in: webView)
        Task { [weak self] in
            await visit.result()
            self?.judgePage()
        }
    }

    fileprivate func pageDidCommit(_ navigation: WKNavigation?) {
        if errand?.navigation === navigation { errand = nil }
        // That page is gone.
        if isGateOverPage { clearGate() }
        ledBy = []
        pageName.arrives(in: webView)
        judgePage()
        showVerdict()
    }

    fileprivate func pageDidFail(_ navigation: WKNavigation?, _ error: Error) {
        if errand != nil, errand?.navigation === navigation {
            if (error as NSError).code == NSURLErrorCancelled { errand?.isLost = .now } else { errand = nil }
        }
        guard pageName.stays(after: navigation, in: webView) else { return }
        judgePage()
        showVerdict()
    }

    /// The shield is about the page the address bar names. While a name is
    /// looked up or a gate is up, that isn't the one that is shown.
    private func showVerdict() {
        guard currentOnchain == nil else { return }
        currentTrust = isAsking ? nil : pageName.verdict
    }

    /// The page is there, and so is what its name leads to:
    /// - the same content, verified or allowed → the shield says so;
    /// - unverified while "Block unverified" is on → the same gate a fresh
    ///   visit gets, over the page;
    /// - other content → the page is loaded again, since WebKit may have
    ///   brought it back as it was left;
    /// - another transport → the gate a typed `bzz://name.eth` gets;
    /// - conflict / anchor disagreement → the red gate, no bypass;
    /// - no answer, a website elsewhere, or another IPNS key than the one in
    ///   the address → nothing says that it is verified, and the page stays.
    ///   A refresh goes where the name leads now.
    /// Nothing here changes the history. What the user asked for since then
    /// goes first: where that comes to nothing, this is done again.
    private func judgePage() {
        guard !isAsking, !pageName.isLeaving, let url = webView.url,
              let visit = pageName.visit, visit.verdict == nil, let outcome = visit.outcome else { return }
        defer { showVerdict() }
        func ask(_ gate: Gate) { self.ask(gate, about: url, visit) }
        switch outcome {
        case .success(.web): break
        case .failure(ENSResolutionError.conflict(let groups, let trust)):
            ask(.conflict(groups: groups, trust: trust))
        case .failure(ENSResolutionError.anchorDisagreement(let largest, let total, let threshold)):
            ask(.anchorDisagreement(largestBucketSize: largest, total: total, threshold: threshold))
        case .failure(let error):
            tabLog.notice("[ens] re-verify on history nav failed for \(visit.name, privacy: .private): \(ENSErrorFormatting.describe(error), privacy: .private)")
        case .success(.content(let content)):
            guard visit.covers(url) else {
                if visit.isAbout(url.nameHost), let codec = BrowserURL.assertedCodec(url), codec != content.codec {
                    ask(.codecMismatch(
                        name: visit.name, path: BrowserURL.extractTail(url), requested: codec, resolved: content.codec
                    ))
                }
                return
            }
            if content.trust.level == .unverified, settings.blockUnverifiedEns, !visit.isWanted {
                ask(.unverifiedUntrusted(url: url, trust: content.trust))
            } else if pageName.isCurrent {
                visit.verdict = content.trust
            } else if !visit.isLoadedAgain {
                visit.isLoadedAgain = true
                webView.reload()
            }
        }
    }

    /// The user wants to go there.
    func navigate(to browserURL: BrowserURL) {
        (isUsers, isTouched, ledBy) = (true, false, [])
        if step == .asked { step = .overtaken }
        go(to: browserURL)
    }

    /// A page sends the tab to a name or an onchain app.
    fileprivate func follow(_ browserURL: BrowserURL, _ type: WKNavigationType) {
        if type == .linkActivated, hasTouched { return navigate(to: browserURL) }
        // Where a name's website leads on, it is still what they asked for.
        if ledBy.isEmpty { isUsers = false }
        go(to: browserURL)
    }

    private func go(to browserURL: BrowserURL) {
        hasNavigated = true
        activeResolveTask?.cancel()
        errand = nil
        resetENSState()
        switch browserURL {
        case .bzz(let target), .ipfs(let target), .ipns(let target), .web(let target):
            loadInWebView(target)
        case .ens(let name, let path, let codec):
            ensStatus = .resolving(name: name, url: browserURL.url)
            activeResolveTask = Task { await resolveAndLoad(name: name, path: path, expectedCodec: codec, displayURL: browserURL.url) }
        case .tez(let name, let path):
            ensStatus = .resolving(name: name, url: browserURL.url)
            activeResolveTask = Task { await resolveAndLoad(name: name, path: path, expectedCodec: nil, displayURL: browserURL.url) }
        case .onchain(let app, let path):
            ensStatus = .fetchingOnchain(app: app, url: browserURL.url)
            activeResolveTask = Task { await fetchAndLoadOnchain(app: app, path: path) }
        }
    }

    // MARK: - Contract-hosted apps

    /// Fetch `html()` with provenance, gate an unverified answer, and
    /// hand the exact bytes to the scheme handler before WebKit loads
    /// the app's canonical origin. Mirrors `resolveAndLoad`.
    private func fetchAndLoadOnchain(app: OnchainAppRef, path: String) async {
        var handedToWebView = false
        defer { if !handedToWebView { endRefreshing() } }

        guard web3Handler != nil else {
            ensStatus = .failed(message: "Onchain apps can't open in a popup tab. Open the link in a new tab.")
            judgePage()
            showVerdict()
            return
        }
        let document: OnchainAppDocument
        do {
            document = try await onchainLoader.load(app)
        } catch {
            if Task.isCancelled { return }
            let message = ENSErrorFormatting.describe(error)
            ensStatus = .failed(message: message)
            let friendly = BrowserURL.onchain(app: app, path: path).url
            presentResolutionFailure(subject: friendly.host(percentEncoded: false) ?? friendly.absoluteString, url: friendly, message: message)
            return
        }
        if Task.isCancelled { return }
        let target = app.canonicalURL(tail: path)
        if document.provenance.hasConflict {
            ensStatus = .idle
            ask(.conflictOnchain(document: document, url: target), about: target)
            return
        }
        if !document.provenance.isTrusted, !OnchainApprovals.shared.isApproved(document.provenance) {
            // Withhold the load — and the shield — until the user opts
            // in to exactly these bytes.
            ensStatus = .idle
            ask(.unverifiedOnchain(document: document, url: target), about: target)
            return
        }
        ensStatus = .idle
        handedToWebView = true
        loadOnchain(document, url: target)
    }

    private func loadOnchain(_ document: OnchainAppDocument, url: URL) {
        web3Handler?.stage(document)
        chainPin.chainID = document.app.chainID
        currentTrust = document.provenance.trust
        currentOnchain = document.provenance
        loadInWebView(url)
    }

    /// Whether the scheme handler can serve `url` right now. The
    /// navigation delegate lets such loads through (our own load,
    /// back/forward, in-app links) and routes everything else through
    /// `navigate(to:)` so it is fetched and gated first.
    fileprivate func hasStagedOnchainDocument(for url: URL) -> Bool {
        web3Handler?.hasStagedDocument(for: url) ?? false
    }

    var isOnchainApp: Bool {
        url?.scheme?.lowercased() == OnchainAppRef.scheme
    }

    /// Single chokepoint for `webView.load`. Syncs adblock state to the
    /// new top URL synchronously beforehand — otherwise the first batch
    /// of subresources can be blocked under the previous tab's allowlist
    /// state. The KVO observer on `webView.url` catches subsequent
    /// changes (redirects, anchor clicks, pushState).
    /// The URL whose friendly error page the web view is showing, so
    /// reload retries the real request instead of the page.
    @ObservationIgnored private(set) var errorPageURL: URL?
    /// Set around `loadSimulatedRequest` so the error page's own
    /// start/finish callbacks don't count as a new navigation.
    @ObservationIgnored private var expectingErrorPageLoad = false

    /// A navigation WebKit gave up on: show what went wrong, for the URL
    /// that failed, in place of the blank view. Cancels (a new
    /// navigation, stop, a download) show nothing.
    func presentLoadFailure(_ error: Error) {
        guard let kind = WebErrorPage.kind(for: error) else { return }
        guard let failed = WebErrorPage.failedURL(error) ?? url else { return }
        errorPageURL = failed
        expectingErrorPageLoad = true
        webView.loadSimulatedRequest(URLRequest(url: failed), responseHTML: WebErrorPage.render(kind, url: failed))
    }

    /// A name that didn't resolve, or an onchain app whose code couldn't
    /// be fetched: the same page as a failed web load, for the pseudo
    /// URL (`ens://name`, `web3://…`) so reload re-resolves.
    func presentResolutionFailure(subject: String, url: URL, message: String) {
        errorPageURL = url
        expectingErrorPageLoad = true
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: WebErrorPage.render(.notResolved(subject: subject, message: message), url: url))
    }

    /// Navigation bookkeeping for the error page: a real navigation
    /// elsewhere forgets it; the page's own callbacks are skipped once.
    func noteNavigationStarted() {
        // Something loads anyway: no reload left to do when shown.
        reloadWhenShown = false
        if expectingErrorPageLoad { return }
        if let errorPageURL, webView.url != errorPageURL { self.errorPageURL = nil }
    }

    func noteNavigationFinished() {
        if expectingErrorPageLoad { expectingErrorPageLoad = false; return }
        errorPageURL = nil
    }

    // MARK: - Page process death

    /// What the tab does when its page's process has died.
    enum ProcessDeathResponse: Equatable {
        /// Reload now: the tab is on screen.
        case reload
        /// Reload when the tab is next shown.
        case reloadWhenShown
        /// It died again soon after the last time: show the error page.
        case showCrashPage
    }

    /// One automatic reload, and another only once 30 s have passed
    /// since the last death (WebKit's own limit), so a page that can't
    /// stay alive doesn't reload in a loop.
    static func processDeathResponse(lastDeath: Date?, now: Date, onScreen: Bool) -> ProcessDeathResponse {
        if let lastDeath, now.timeIntervalSince(lastDeath) < 30 { return .showCrashPage }
        return onScreen ? .reload : .reloadWhenShown
    }

    @ObservationIgnored private var lastProcessDeath: Date?
    @ObservationIgnored private var reloadWhenShown = false
    @ObservationIgnored private var foregroundObserver: NSObjectProtocol?

    /// Shown: the tab's web view is in the window and the app isn't in
    /// the background (where a reload could just be reclaimed again).
    private var isShown: Bool {
        webView.window != nil && UIApplication.shared.applicationState != .background
    }

    /// The page's process died: iOS reclaims page processes under
    /// memory pressure (more often while the app is in the background),
    /// and pages can crash WebKit. The view is left blank. Handling it
    /// here replaces WebKit's own fallback, which reloads once but on a
    /// second death within 30 s gives up and leaves a blank tab with no
    /// address to reload. The tab reloads through `reload()` (so names
    /// re-resolve), waits until it's shown when it's in the background,
    /// and gives a page that keeps dying an error page that keeps its
    /// address; reload or Try again retries it. Like WebKit, a tab that
    /// isn't shown (another tab is, or the app is in the background)
    /// reloads when it's shown again.
    fileprivate func pageProcessDied() {
        // The page that asked for these is gone, and a hidden tab reloads
        // only when it's shown.
        cancelDialog()
        cancelPermissionPrompts()
        swarmBridge?.cancelSubscriptions()
        endFind()
        endRefreshing()
        // Nor does it say what became of what it was asked for.
        pageName.stops()
        errand = nil
        step = nil
        let now = Date()
        let response = Self.processDeathResponse(lastDeath: lastProcessDeath, now: now, onScreen: isShown)
        lastProcessDeath = now
        tabLog.error("Page process died: \(String(describing: response), privacy: .public)")
        switch response {
        case .reload:
            reload()
        case .reloadWhenShown:
            reloadWhenShown = true
        case .showCrashPage:
            guard let page = errorPageURL ?? url else { return }
            errorPageURL = page
            expectingErrorPageLoad = true
            webView.loadSimulatedRequest(URLRequest(url: page), responseHTML: WebErrorPage.render(.pageCrashed, url: page))
        }
    }

    /// The tab came on screen (or the app to the foreground).
    private func tabShown() {
        reloadIfShown()
        presentDialogIfShown()
    }

    /// Finishes a reload put off because the page died while the tab
    /// wasn't shown.
    private func reloadIfShown() {
        guard reloadWhenShown, isShown else { return }
        reloadWhenShown = false
        reload()
    }

    // MARK: - JavaScript dialogs

    /// A page's `alert()`, `confirm()` or `prompt()`. The page's scripts
    /// wait until it's answered.
    struct PageDialog: Equatable {
        enum Kind: String { case alert, confirm, prompt }
        let id = UUID()
        let kind: Kind
        /// The host of the frame that asked (an embedded frame's own).
        let host: String
        let message: String
        let defaultText: String?
        let isMainFrame: Bool
    }

    /// The dialog waiting for an answer; one at a time, since the page is
    /// blocked until it's answered.
    private(set) var pendingDialog: PageDialog?
    @ObservationIgnored private var dialogCompletion: ((Bool, String?) -> Void)?
    @ObservationIgnored private weak var dialogAlert: UIAlertController?

    /// WebKit asked for a dialog. Shown as an alert while the tab is on
    /// screen, otherwise held until it is (as desktop browsers do for
    /// background tabs). Before, Freedom left WebKit's defaults: alerts
    /// vanished and every confirm() answered Cancel.
    fileprivate func runDialog(_ dialog: PageDialog, completion: @escaping (Bool, String?) -> Void) {
        guard pendingDialog == nil else { completion(false, nil); return }
        pendingDialog = dialog
        dialogCompletion = completion
        presentDialogIfShown()
    }

    /// Answers the pending dialog: OK (`accept`, with `text` for a prompt)
    /// or Cancel. Closes the alert if it's showing.
    func answerDialog(accept: Bool, text: String? = nil) {
        guard let completion = dialogCompletion else { return }
        dialogCompletion = nil
        pendingDialog = nil
        if let alert = dialogAlert {
            dialogAlert = nil
            alert.presentingViewController?.dismiss(animated: true)
        }
        completion(accept, text)
    }

    /// The page went away (navigation, process death, the tab closing):
    /// the dialog is answered with Cancel.
    func cancelDialog() {
        answerDialog(accept: false)
    }

    private func presentDialogIfShown() {
        guard let dialog = pendingDialog, dialogAlert == nil, isShown,
              let presenter = webView.window?.rootViewController?.topMostPresented else { return }
        let alert = UIAlertController(title: dialog.host, message: dialog.message, preferredStyle: .alert)
        // Tapping a button closes the alert itself: forget it before answering.
        let answer: (Bool, Bool) -> Void = { [weak self, weak alert] accept, withText in
            guard let self, self.pendingDialog?.id == dialog.id else { return }
            self.dialogAlert = nil
            self.answerDialog(accept: accept, text: withText ? (alert?.textFields?.first?.text ?? "") : nil)
        }
        switch dialog.kind {
        case .alert:
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in answer(true, false) })
        case .confirm:
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answer(false, false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in answer(true, false) })
        case .prompt:
            alert.addTextField { $0.text = dialog.defaultText }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answer(false, false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in answer(true, true) })
        }
        dialogAlert = alert
        presenter.present(alert, animated: true)
    }

    private func loadInWebView(_ url: URL, _ visit: PageName.Visit? = nil, count: Int = 1) {
        adblock.updateURL(url, for: contentController)
        pageName.bring(url, visit)
        let navigation = webView.load(URLRequest(url: url))
        errand = isUsers ? Errand(url: url, visit: visit, navigation: navigation, count: count) : nil
        showVerdict()
    }

    /// Loads what a name leads to, which the user may see.
    private func load(_ visit: PageName.Visit, at url: URL) {
        visit.isWanted = true
        loadInWebView(url, visit)
    }

    /// Whether a page, by script, is sending the tab to a name nobody has
    /// looked up: `location = "bzz://other.eth"`, or a new pop-up's first
    /// page. The tab's own loads and the open page's have an answer.
    fileprivate func isSent(to url: URL) -> Bool {
        !expectingErrorPageLoad && !pageName.covers(url)
    }

    /// Kicks off a Rust-side preload for `ipfs://` / `ipns://`
    /// top-level loads. The reader resolves providers, fetches root
    /// blocks, and warms the cache in parallel with WebKit's request,
    /// so the scheme-handler request typically hits a hot block tree.
    /// Replaces any in-flight preload (one per tab); the previous
    /// task is cancelled.
    ///
    /// Triggered from `WKNavigationDelegate.decidePolicyFor` rather
    /// than from `loadInWebView` — that's the earliest hook that sees
    /// every main-frame navigation, including WebKit-initiated ones
    /// (in-page link clicks, JS-driven `location.href` assignments,
    /// pushState navigations) which never reach `loadInWebView`.
    /// Address-bar / ENS / tab-restore loads also flow through
    /// `decidePolicyFor` (as `.other` navigation type) so coverage
    /// is preserved without a second trigger site.
    fileprivate func triggerIpfsPreload(for url: URL) {
        cancelActivePreload()
        guard let gatewayPath = IpfsSchemeHandler.gatewayStylePath(for: url) else { return }
        let id = ipfs.preload(path: gatewayPath)
        activePreloadID = id
    }

    /// Begin a top-level navigation context for the scheme handler's
    /// correlation-header stamping. Called from
    /// `WKNavigationDelegate.decidePolicyFor` on every main-frame
    /// `ipfs://` / `ipns://` navigation, alongside the preload
    /// trigger.
    fileprivate func beginIpfsNavContext(for url: URL) {
        guard let path = IpfsSchemeHandler.gatewayStylePath(for: url) else { return }
        ipfsNavContext.begin(topLevelPath: path)
        if activeIpfsTopLevelPath != path {
            activeIpfsTopLevelPath = path
        }
    }

    fileprivate func endIpfsNavContext() {
        ipfsNavContext.end()
        if activeIpfsTopLevelPath != nil {
            activeIpfsTopLevelPath = nil
        }
    }

    /// Pre-streaming loading-label for the URL pill, derived from the
    /// Rust gateway's progress snapshot. Returns `nil` outside of an
    /// `ipfs://` / `ipns://` navigation, and once the root request
    /// reaches a terminal phase (streaming / completed / failed /
    /// cancelled — at that point the existing fractional bar or the
    /// page's own error UI is the right thing to show). Otherwise
    /// returns a phase-derived display string using the mapping
    /// documented in `freedom-ipfs/docs/mobile-progress-api.md`.
    var ipfsLoadingLabel: String? {
        guard let topLevelPath = activeIpfsTopLevelPath else { return nil }
        guard let snapshot = ipfs.progressSnapshot else {
            return IpfsProgressPhaseDisplay.fallbackText
        }
        // Prefer the root request (path matches the top-level path).
        // Once the root completes and drops out of `active`, fall
        // back to any active item the gateway has stamped with our
        // navigation's `top_level_path` — those are subresources
        // (CSS / JS / images) of the same page, and surfacing their
        // phase keeps the pill informative through the whole load.
        let target = snapshot.active.first { $0.path == topLevelPath }
            ?? snapshot.active.first { $0.topLevelPath == topLevelPath }
        guard let target, let phase = target.phase else {
            return IpfsProgressPhaseDisplay.fallbackText
        }
        if IpfsProgressPhaseDisplay.isTerminal(phase) {
            return nil
        }
        return target.displayPhase ?? IpfsProgressPhaseDisplay.fallbackText
    }

    /// Unified loading-pill text that surfaces whichever step is
    /// currently in flight. ENS name resolution wins when active —
    /// IPFS hasn't started yet at that point. After ENS finishes
    /// (or for non-ENS navigations) this delegates to the IPFS
    /// gateway's reported phase. Returns `nil` when the page is
    /// idle / fully rendered, hiding the pill entirely.
    var loadingState: String? {
        switch ensStatus {
        case .resolving(let name, _):
            return "Resolving \(name)…"
        case .fetchingOnchain(let app, _):
            return "Fetching app \(app.shortLabel) from chain…"
        case .idle, .failed:
            return ipfsLoadingLabel
        }
    }

    fileprivate func cancelActivePreload() {
        guard activePreloadID != 0 else { return }
        _ = ipfs.cancelPreload(taskID: activePreloadID)
        activePreloadID = 0
    }

    /// Single chokepoint for tearing down the per-navigation IPFS
    /// state — preload + correlation context. Keeps the two coupled
    /// so a future failure callback can't cancel the preload but
    /// forget to end the context (or vice versa).
    fileprivate func tearDownActiveIpfsNavigation() {
        cancelActivePreload()
        endIpfsNavContext()
    }

    private func resetENSState() {
        clearGate()
        ensStatus = .idle
        currentTrust = nil
        currentOnchain = nil
        chainPin.chainID = nil
    }

    /// Asks the user before the tab goes to `url`, or shows the page it has
    /// there.
    private func ask(_ gate: Gate, about url: URL, _ visit: PageName.Visit? = nil) {
        (gatedURL, gatedVisit) = (url, visit)
        pendingGate = gate
        isTouched = false
    }

    private func clearGate() {
        pendingGate = nil
        (gatedURL, gatedVisit) = (nil, nil)
    }

    /// One-shot bypass of the current unverified gate. Conflict and
    /// anchorDisagreement gates deliberately don't expose this.
    func continuePastGate() {
        (isUsers, isTouched) = (true, false)
        switch pendingGate {
        case .unverifiedUntrusted(let url, _):
            guard let visit = gatedVisit else { return }
            // To load a page that came back like a new one would put it into
            // the history twice.
            let isShown = isGateOverPage
            clearGate()
            ensStatus = .idle
            if isShown {
                visit.isWanted = true
                judgePage()
            } else {
                load(visit, at: url)
            }
        case .unverifiedOnchain(let document, let url):
            // Remembered for this chain + contract + exact hash for the
            // rest of the process; different bytes warn again.
            OnchainApprovals.shared.approve(document.provenance)
            clearGate()
            ensStatus = .idle
            loadOnchain(document, url: url)
        case .codecMismatch(let name, let path, _, _):
            navigate(to: TezosDomains.isName(name) ? .tez(name: name, path: path) : .ens(name: name, path: path, codec: nil))
        case .conflict, .anchorDisagreement, .conflictOnchain, nil:
            return
        }
    }

    /// Re-run the gated navigation — the onchain conflict gate's "Try
    /// again": a fresh fetch through the same ladder, which resolves an
    /// honest reorg on its own and re-gates a persistent disagreement.
    func retryGatedNavigation() {
        guard case .conflictOnchain(let document, _) = pendingGate else { return }
        clearGate()
        navigate(to: .onchain(app: document.app, path: document.app.canonicalURL(tail: "").path))
    }

    func dismissGate() {
        // The address bar goes back to what is on screen: the page the
        // user was on, the one they left for a page that came back and is
        // refused, or the home page.
        let isOverPage = isGateOverPage
        drop()
        showVerdict()
        // The page that is shown may be waiting for an answer of its own.
        if !isOverPage, webView.backForwardList.currentItem != nil { return judgePage() }
        guard isOverPage, let (left, name, isGone) = pageName.refuses(in: webView) else {
            hasNavigated = false
            return
        }
        guard isGone else { return steps(webView.go(to: left)) }
        let there = BrowserURL.classify(left.url)
        if let name, there?.isName != true {
            navigate(to: .ens(name: name, path: BrowserURL.extractTail(left.url), codec: nil))
        } else {
            navigate(to: there ?? .web(left.url))
        }
    }

    func goBack()    { steps(webView.goBack()) }
    func goForward() { steps(webView.goForward()) }

    private func steps(_ navigation: WKNavigation?) {
        if navigation != nil { step = .asked }
    }

    /// Occurrences of `query` in the page's rendered text — the number
    /// the address bar's "On This Page" row shows while typing. Zero
    /// before the tab has loaded anything or when the script fails.
    func countMatches(_ query: String) async -> Int {
        guard hasNavigated, query.count >= FindInPage.minimumQueryLength else { return 0 }
        let result = try? await webView.evaluateJavaScript(FindInPage.countScript(for: query))
        return (result as? NSNumber)?.intValue ?? 0
    }

    /// Hand a typed term to the system find navigator: it opens already
    /// searching, first match highlighted, arrows for the rest, Done to
    /// leave (Safari's "On This Page" flow).
    func startFind(_ query: String) {
        guard hasNavigated, let interaction = webView.findInteraction else { return }
        isFinding = true
        // Safari keeps the keyboard up in find mode so the term can be
        // edited in place. The address bar has just resigned; presenting
        // in the same run loop races its keyboard dismissal and the
        // navigator's search field loses first responder. Let the
        // dismissal settle, then present — the field takes focus and the
        // keyboard returns with the navigator on top of it.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, isFinding else { return }
            interaction.searchText = query
            interaction.presentFindNavigator(showingReplace: false)
            interaction.findNext()
            self.watchFindNavigator()
        }
    }

    private func watchFindNavigator() {
        // UIFindInteraction has no host callback for Done; watch the
        // navigator's visibility so the chrome returns when it closes.
        findWatchTask?.cancel()
        findWatchTask = Task { [weak self] in
            // Give the presentation a moment before the first check.
            try? await Task.sleep(nanoseconds: 500_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { return }
                if webView.findInteraction?.isFindNavigatorVisible != true {
                    isFinding = false
                    return
                }
            }
        }
    }

    /// A navigation ends any find session (highlights would be stale).
    func endFind() {
        findWatchTask?.cancel()
        findWatchTask = nil
        webView.findInteraction?.dismissFindNavigator()
        isFinding = false
    }
    /// Re-resolves ENS-origin pages so a rotated content-hash is picked up;
    /// otherwise delegates to WKWebView.reload which re-fetches the current URL.
    /// The handler's own ENS cache would honor `webView.reload()` until its
    /// TTL expires — routing through `navigate(.ens)` forces a fresh
    /// resolve every time, matching the "pull-to-refresh = bypass cache"
    /// contract.
    func reload() {
        // An error page: retry the request that failed (desktop "retry
        // on reload"), through the name pipeline when it is a name.
        if let failed = errorPageURL {
            errorPageURL = nil
            navigate(to: BrowserURL.classify(failed) ?? .web(failed))
            return
        }
        // What the user is asked about, not the page behind it.
        if let gatedURL { return navigate(to: BrowserURL.classify(gatedURL) ?? .web(gatedURL)) }
        // `classify` rewrites any `.eth`-host URL — regardless of codec
        // scheme — to `.ens(name:, path:)` so the path survives the
        // re-resolve. Without `classify`, `bzz://vitalik.eth/blog`
        // would lose `/blog` on pull-to-refresh.
        if let url, let name = pageName.name(behind: url) {
            return navigate(to: .ens(name: name, path: BrowserURL.extractTail(url), codec: nil))
        }
        switch url.flatMap(BrowserURL.classify) {
        case .ens(_, _, _)?, .tez(_, _)?, .onchain(_, _)?:
            // Onchain apps re-fetch `html()` too, so a redeployed
            // contract (or changed bytes) is picked up and re-gated.
            navigate(to: BrowserURL.classify(url!)!)
        default:
            drop()
            errand = nil
            webView.reload()
        }
    }
    func stop() {
        activeResolveTask?.cancel()
        if isLookingUp { ensStatus = .idle }
        (errand, ledBy) = (nil, [])
        cancelActivePreload()
        webView.stopLoading()
        step = nil
        pageName.stops()
        judgePage()
        showVerdict()
    }

    /// Tab is closing (TabStore.close) — release its subscription
    /// pipelines; the registry outlives the tab. Not part of `stop()`
    /// because the toolbar stop-loading button also calls that, and a
    /// stopped-but-alive page keeps its subscriptions per the SWIP.
    func teardownSwarmSubscriptions() {
        swarmBridge?.cancelSubscriptions()
        // Same lifecycle point for radicle: unhook the tab's seed-status
        // relay from the session-scoped tracker.
        radicleBridge?.detach()
    }

    /// Render the current webview contents at a reduced width as JPEG bytes.
    /// Used for persisting tab thumbnails.
    func snapshot() async -> Data? {
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 600
        return await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            webView.takeSnapshot(with: config) { image, _ in
                cont.resume(returning: image?.jpegData(compressionQuality: 0.7))
            }
        }
    }

    /// Thumbnail for a tab whose web view is not on screen (opened in
    /// the background). WebKit paints only views that are in a window,
    /// so the view is parked behind the app's root view for a moment,
    /// snapshotted, and taken out again — unless it was mounted by the
    /// tab becoming active meanwhile, in which case it is left alone.
    func snapshotOffscreen() async -> Data? {
        if webView.window != nil { return await snapshot() }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow)
        else { return nil }
        webView.frame = window.bounds
        window.insertSubview(webView, at: 0)
        window.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 400_000_000)
        let data = await snapshot()
        if webView.superview === window { webView.removeFromSuperview() }
        return data
    }

    /// `expectedCodec` is the transport the user typed or clicked
    /// (`bzz://name.eth`); a resolution on another codec gates instead
    /// of silently switching schemes (desktop parity; the scheme
    /// handlers enforce the same rule for subresource fetches).
    private func resolveAndLoad(name: String, path: String, expectedCodec: ENSContentCodec?, displayURL: URL) async {
        // Paths that never reach webView.load (gates, resolve failures,
        // unsupported codecs, task cancellation) need to stop the pull
        // spinner explicitly; the webview-load path rides the isLoading
        // observer instead.
        var handedToWebView = false
        defer { if !handedToWebView { endRefreshing() } }

        let result: ENSResolvedContent
        let visit: PageName.Visit
        do {
            if ledBy.contains(name.lowercased()) { throw TezosDomainsError.leadsBack }
            visit = pageName.lookUp(name)
            switch try await visit.resolution() {
            case .content(let content):
                result = content
            case .web(let target, _):
                // A Tezos Domains HTTP(S) website record: navigate to it
                // directly, as desktop does; the page is ordinary web, or
                // another name.
                if Task.isCancelled { return }
                ledBy.append(visit.name)
                handedToWebView = true
                if let next = BrowserURL.classify(target), next.isName { return go(to: next) }
                ensStatus = .idle
                loadInWebView(target)
                return
            }
        } catch ENSResolutionError.conflict(let groups, let trust) {
            if Task.isCancelled { return }
            ensStatus = .idle
            ask(.conflict(groups: groups, trust: trust), about: displayURL)
            return
        } catch ENSResolutionError.anchorDisagreement(let largest, let total, let threshold) {
            if Task.isCancelled { return }
            ensStatus = .idle
            ask(.anchorDisagreement(largestBucketSize: largest, total: total, threshold: threshold), about: displayURL)
            return
        } catch {
            if Task.isCancelled { return }
            let message = ENSErrorFormatting.describe(error)
            ensStatus = .failed(message: message)
            presentResolutionFailure(subject: name, url: displayURL, message: message)
            return
        }
        if Task.isCancelled { return }
        // Typed scheme is an assertion: `bzz://vitalik.eth` on an IPFS
        // contenthash stops here with "resolves to ipfs, not bzz" and a
        // one-tap way through on the resolved transport.
        if let expectedCodec, result.codec != expectedCodec {
            ensStatus = .idle
            ask(
                .codecMismatch(name: name, path: path, requested: expectedCodec, resolved: result.codec),
                about: displayURL
            )
            return
        }
        let finalURL = Self.appendingPath(path, to: result.uri)
        if result.trust.level == .unverified, settings.blockUnverifiedEns {
            // Withhold the load, and the shield, until the user opts in.
            ensStatus = .idle
            ask(.unverifiedUntrusted(url: finalURL, trust: result.trust), about: finalURL, visit)
            return
        }
        ensStatus = .idle
        handedToWebView = true
        load(visit, at: finalURL)
    }

    /// Reattach the source URL's path/query/fragment (captured by
    /// `BrowserURL.classify` as a percent-encoded tail) to the resolved
    /// `<codec>://name` URI. Empty path returns `base` unchanged so a
    /// bare-name navigation doesn't grow a trailing slash that previous
    /// `loadInWebView(result.uri)` calls did not produce — keeps URL
    /// identity stable across the patch for HistoryStore dedup.
    ///
    /// URLComponents-based reassembly (over string concat) is load-bearing:
    /// ENSIP-15 normalization can produce non-ASCII hosts (emoji.eth, IDN
    /// labels) that `URL(string:)` rejects.
    /// Round-tripping through `URL(string: "\(scheme)://\(host)\(path)")`
    /// would lose that handling and silently drop the path on non-ASCII
    /// names via the `?? base` fallback.
    private static func appendingPath(_ path: String, to base: URL) -> URL {
        if path.isEmpty { return base }
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        let (pathPart, queryPart, fragmentPart) = Self.splitTail(path)
        comps.percentEncodedPath = pathPart.hasPrefix("/") ? pathPart : "/" + pathPart
        comps.percentEncodedQuery = queryPart
        comps.percentEncodedFragment = fragmentPart
        return comps.url ?? base
    }

    /// Pull the packed `/path?query#fragment` tail back into its three
    /// URLComponents pieces. Mirrors how `BrowserURL.extractTail` glued
    /// them together at classify time.
    private static func splitTail(_ tail: String) -> (path: String, query: String?, fragment: String?) {
        var rest = tail[...]
        let fragment: String?
        if let hashIdx = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hashIdx)...])
            rest = rest[..<hashIdx]
        } else {
            fragment = nil
        }
        let query: String?
        if let qIdx = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: qIdx)...])
            rest = rest[..<qIdx]
        } else {
            query = nil
        }
        return (String(rest), query, fragment)
    }

    private func observeWebView() {
        // WKWebView posts KVO on the main thread, so these closures execute
        // on the same actor as BrowserTab. Use assumeIsolated to mutate state
        // without bouncing through Task { @MainActor in … }. Writes are
        // guarded by value-change checks because @Observable invalidates
        // downstream views on every setter call regardless of the new value.
        observations.append(webView.observe(\.url, options: .new) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, self.url != wv.url else { return }
                self.url = wv.url
                self.step = nil
                self.pageName.moves(in: wv)
                // Redundant for `loadInWebView`-initiated loads (host already
                // matches and updateURL early-returns); required for
                // redirects, anchor clicks, and pushState.
                self.adblock.updateURL(wv.url, for: self.contentController)
                // Leaving a `web3:` origin (link out to https, etc.)
                // ends the app: no pinned chain, no app provenance, no
                // shield claiming the new page was fetched from chain.
                if wv.url?.scheme?.lowercased() != OnchainAppRef.scheme, self.currentOnchain != nil {
                    self.currentOnchain = nil
                    self.chainPin.chainID = nil
                    self.showVerdict()
                }
            }
        })
        observations.append(webView.observe(\.title, options: .new) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let new = wv.title ?? ""
                guard self.title != new else { return }
                self.title = new
            }
        })
        observations.append(webView.observe(\.estimatedProgress, options: .new) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, abs(self.progress - wv.estimatedProgress) >= 0.01 else { return }
                self.progress = wv.estimatedProgress
            }
        })
        observations.append(webView.observe(\.canGoBack, options: .new) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, self.canGoBack != wv.canGoBack else { return }
                self.canGoBack = wv.canGoBack
            }
        })
        observations.append(webView.observe(\.canGoForward, options: .new) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, self.canGoForward != wv.canGoForward else { return }
                self.canGoForward = wv.canGoForward
            }
        })
        observations.append(webView.observe(\.isLoading, options: .new) { [weak self] wv, _ in
            MainActor.assumeIsolated {
                guard let self, self.isLoading != wv.isLoading else { return }
                self.isLoading = wv.isLoading
                // Every webview-phase termination (didFinish, didFail,
                // didFailProvisionalNavigation, stopLoading) flips isLoading
                // back to false — one hook covers them all.
                if !wv.isLoading { self.endRefreshing() }
            }
        })
        observations.append(webView.scrollView.observe(\.contentOffset, options: .new) { [weak self] sv, _ in
            MainActor.assumeIsolated {
                self?.handleScroll(scrollView: sv)
            }
        })
    }

    /// Threshold below which the chrome stays expanded — covers
    /// rubber-banding past the top edge plus a small dead zone so the
    /// user doesn't bounce-shrink the chrome from the home position.
    private static let chromeCompactTopThreshold: CGFloat = 8

    /// Movement (in points) the user has to scroll in the current
    /// direction before we toggle the chrome state. Avoids flapping
    /// from tiny accidental drags.
    private static let chromeCompactDeltaThreshold: CGFloat = 10

    /// Best-effort detection of fixed/sticky bottom UI on the page.
    /// Approximates Safari's "reserve space for the page's nav bar"
    /// behavior — true Safari uses a private layout-negotiation
    /// system; we fake it by scanning likely candidate elements (nav,
    /// footer, body's direct children, role="navigation") for
    /// fixed/sticky positioning that lands near the bottom edge with
    /// meaningful size.
    ///
    /// SPAs (React/Vue/Svelte) often render `<body><div id="app"/>`
    /// in the initial HTML and mount their UI after `didFinish` —
    /// so the probe is re-run at increasing delays. The schedule is
    /// cancelled on the next navigation so a slow page doesn't
    /// override a faster subsequent one.
    fileprivate func detectBottomChromeMode() {
        bottomChromeProbeTask?.cancel()
        bottomChromeProbeTask = Task { @MainActor [weak self] in
            await self?.probeBottomChromeOnce()
            for delayMs in [400, 1200, 2500] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                if Task.isCancelled { return }
                await self?.probeBottomChromeOnce()
            }
        }
    }

    fileprivate func cancelBottomChromeProbe() {
        bottomChromeProbeTask?.cancel()
        bottomChromeProbeTask = nil
    }

    /// Sets the chrome's look when a page commits: the look its history
    /// entry had last time (Back, Forward, a reload), or the defaults
    /// until `didFinish` measures a page not seen before. Until the
    /// commit, the page being left keeps its own. (Clearing at the start
    /// of every navigation and measuring again after it finished resized
    /// a restored page up to three times, so a swipe back flickered.)
    fileprivate func applySurfaceForCommittedPage() {
        surfaceGeneration &+= 1
        cancelBottomChromeProbe()
        committedItem = webView.backForwardList.currentItem
        let surface = committedItem.flatMap { rememberedSurfaces[ObjectIdentifier($0)]?.surface } ?? PageSurface()
        if themeColor != surface.themeColor { themeColor = surface.themeColor }
        if bottomChromeMode != surface.bottomChromeMode { bottomChromeMode = surface.bottomChromeMode }
        if bottomNavColor != surface.bottomNavColor { bottomNavColor = surface.bottomNavColor }
    }

    /// Notes the look of the page on screen against its history entry.
    private func rememberSurface() {
        guard let item = committedItem else { return }
        let list = webView.backForwardList
        let inHistory = Set((list.backList + list.forwardList + [list.currentItem].compactMap { $0 }).map(ObjectIdentifier.init))
        rememberedSurfaces = rememberedSurfaces.filter { inHistory.contains($0.key) }
        rememberedSurfaces[ObjectIdentifier(item)] = (item, PageSurface(
            themeColor: themeColor, bottomChromeMode: bottomChromeMode, bottomNavColor: bottomNavColor
        ))
    }

    private func probeBottomChromeOnce() async {
        // Hit-test the bottom-center pixel of the viewport, then walk
        // up the ancestor chain until we either find a container that
        // looks like a nav bar (substantial height/width, anchored to
        // the bottom edge) or fall through to body. This catches
        // bottom UI regardless of CSS positioning — `position: fixed`,
        // `sticky`, OR a flex-column layout where the nav is just the
        // last child of a viewport-sized container (a common Vue/React
        // pattern that the previous position-only heuristic missed).
        //
        // When a match is found, also sample the effective background
        // color (walking up if the matched element is transparent) so
        // the native chrome can paint its region in the same color —
        // Safari's seamless-extension trick.
        let js = """
        (function() {
            var vh = window.innerHeight;
            var vw = window.innerWidth;
            if (vh < 200 || vw < 200) return null;
            var probeY = vh - 30;
            var el = document.elementFromPoint(vw / 2, probeY);
            if (!el || el === document.body || el === document.documentElement) return null;
            var transparent = /^rgba?\\([^)]+,\\s*0(?:\\.0+)?\\s*\\)$/;
            var maxNavHeight = vh * 0.25;
            while (el && el !== document.body && el !== document.documentElement) {
                var r = el.getBoundingClientRect();
                var anchoredBottom = r.bottom >= vh - 60 && r.bottom <= vh + 20;
                var navSized = r.height >= 40 && r.height <= maxNavHeight && r.width >= vw * 0.5;
                if (anchoredBottom && navSized) {
                    if (el.querySelector('a, button, [role="button"], [role="tab"], [role="link"]')) {
                        var bgEl = el;
                        var bgColor = null;
                        while (bgEl && bgEl !== document.documentElement) {
                            var bg = window.getComputedStyle(bgEl).backgroundColor;
                            if (bg && bg !== 'transparent' && !transparent.test(bg)) {
                                bgColor = bg;
                                break;
                            }
                            bgEl = bgEl.parentElement;
                        }
                        return { hasBottomUI: true, bgColor: bgColor };
                    }
                }
                el = el.parentElement;
            }
            return null;
        })()
        """
        let result = try? await webView.evaluateJavaScript(js)
        // Bail if the navigation cycled out from under us — the JS we
        // just ran is for a page we've since left, and writing its
        // result would override the new page's reset-to-`.overlay`.
        if Task.isCancelled { return }
        let dict = result as? [String: Any]
        let hasBottomUI = (dict?["hasBottomUI"] as? Bool) ?? false
        let nextMode: BottomChromeMode = hasBottomUI ? .reserved : .overlay
        let nextColor = (dict?["bgColor"] as? String).flatMap(UIColor.init(cssRGB:))
        if bottomChromeMode != nextMode { bottomChromeMode = nextMode }
        if bottomNavColor != nextColor { bottomNavColor = nextColor }
        rememberSurface()
    }

    /// Reads the page's `<meta name="theme-color">` after navigation
    /// commits and stores the parsed `UIColor` for the top-safe-area
    /// background. Honors media-conditional tags — pages can ship
    /// separate light/dark colors via
    /// `<meta name="theme-color" content="..." media="(prefers-color-scheme: dark)">`
    /// and we pick the first whose media query matches; falls back to
    /// the no-`media` tag. Hex-only parser; non-hex values
    /// (rgb/hsl/named) are silently ignored so we fall back to nil.
    fileprivate func extractThemeColor() {
        let js = """
        (function() {
            var metas = document.querySelectorAll('meta[name="theme-color"]');
            var fallback = null;
            for (var i = 0; i < metas.length; i++) {
                var media = metas[i].getAttribute('media');
                if (!media) {
                    fallback = metas[i].content;
                } else if (window.matchMedia(media).matches) {
                    return metas[i].content;
                }
            }
            return fallback;
        })()
        """
        let generation = surfaceGeneration
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            let color = (result as? String).flatMap(UIColor.init(hex:))
            // KVO/JS callback arrives on main; set the @Observable
            // property directly. assumeIsolated mirrors the surrounding
            // observer style.
            MainActor.assumeIsolated {
                // Another page has committed since: not its color.
                guard self.surfaceGeneration == generation else { return }
                if self.themeColor != color { self.themeColor = color }
                self.rememberSurface()
            }
        }
    }

    private func handleScroll(scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        // Near the top — always expanded. Catches both fresh-load and
        // pull-to-refresh / rubber-band overscroll.
        if y < Self.chromeCompactTopThreshold {
            if chromeIsCompact { chromeIsCompact = false }
            lastScrollY = y
            return
        }
        // Programmatic scrolls (WKWebView restoring a remembered offset
        // on back-nav, anchor jumps, JS scrollTo) shouldn't flip the
        // chrome — only user-driven drags / their decelerations should.
        // Keep the anchor in sync so the next real drag still sees a
        // sensible delta.
        guard scrollView.isDragging || scrollView.isDecelerating else {
            lastScrollY = y
            return
        }
        let delta = y - lastScrollY
        if delta > Self.chromeCompactDeltaThreshold {
            if !chromeIsCompact { chromeIsCompact = true }
            lastScrollY = y
        } else if delta < -Self.chromeCompactDeltaThreshold {
            if chromeIsCompact { chromeIsCompact = false }
            lastScrollY = y
        }
        // Within the dead zone — keep state, leave the anchor alone so
        // small jitters don't slowly drift the threshold past us.
    }
}

/// Bridges WebKit's window-management callbacks to the tab layer. Without
/// a `WKUIDelegate` implementing `createWebViewWith`, `window.open` (and
/// `target="_blank"`) returns null in every page and no navigation happens
/// — dapps that open editors/viewers in new tabs silently degrade to
/// same-tab fallbacks. The actual tab creation lives in TabStore (it owns
/// the service dependencies); this just forwards.
private final class UIDelegate: NSObject, WKUIDelegate {
    weak var owner: BrowserTab?

    // JavaScript dialogs (`BrowserTab.runDialog`); without an owner, WebKit's
    // defaults: nothing shown, Cancel.

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        MainActor.assumeIsolated {
            guard let owner else { completionHandler(); return }
            owner.runDialog(Self.dialog(.alert, message, nil, frame)) { _, _ in completionHandler() }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let owner else { completionHandler(false); return }
            owner.runDialog(Self.dialog(.confirm, message, nil, frame)) { accept, _ in completionHandler(accept) }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        MainActor.assumeIsolated {
            guard let owner else { completionHandler(nil); return }
            owner.runDialog(Self.dialog(.prompt, prompt, defaultText, frame)) { accept, text in completionHandler(accept ? (text ?? "") : nil) }
        }
    }

    private static func dialog(_ kind: BrowserTab.PageDialog.Kind, _ message: String, _ defaultText: String?, _ frame: WKFrameInfo) -> BrowserTab.PageDialog {
        let origin = frame.securityOrigin
        let host = origin.host.isEmpty ? (frame.request.url?.host() ?? "This page") : origin.host
        return BrowserTab.PageDialog(kind: kind, host: host, message: message, defaultText: defaultText, isMainFrame: frame.isMainFrame)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        MainActor.assumeIsolated {
            // Contract-hosted apps get no page-created windows (desktop
            // parity; the CSP sandbox already denies popups, this is
            // the belt to its braces).
            if owner?.isOnchainApp == true { return nil }
            // `target="_blank"` onto an `ethereum:` payment link: the
            // wallet's Send form, not a tab.
            if let url = navigationAction.request.url, url.scheme?.lowercased() == EthereumURI.scheme {
                owner?.onEthereumURI?(url)
                return nil
            }
            // `target="_blank"` onto mailto:/tel:/an app scheme: consent
            // and the system, not a tab.
            if let url = navigationAction.request.url, ExternalLinks.isExternal(url) {
                owner?.requestExternalOpen(url)
                return nil
            }
            return owner?.onCreatePopup?(configuration)
        }
    }

    /// Only fires for pages WebKit itself opened via `createWebViewWith`
    /// (`window.close()` is a no-op for user-opened tabs) — so closing
    /// the tab here can't be triggered by arbitrary tabs.
    func webViewDidClose(_ webView: WKWebView) {
        MainActor.assumeIsolated { owner?.onRequestClose?() }
    }

    /// Long-press on a link: a preview of the target plus our actions.
    /// Without this WebKit shows its own preview with Open / Copy / Share
    /// (or nothing at all when the page opts out) — this is the desktop
    /// link + image context menu.
    func webView(
        _ webView: WKWebView,
        contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
        completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
    ) {
        guard let link = elementInfo.linkURL else { completionHandler(nil); return }
        MainActor.assumeIsolated {
            guard let owner else { completionHandler(nil); return }
            Task { @MainActor in
                let touched = await owner.touchedElement()
                let configuration = webView.configuration
                let config = UIContextMenuConfiguration(identifier: nil, previewProvider: {
                    LinkPreviewController(url: link, configuration: configuration)
                }, actionProvider: { _ in
                    var items: [UIMenuElement] = [
                        UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { _ in
                            owner.onOpenInNewTab?(link, false)
                        },
                        UIAction(title: "Open in Background", image: UIImage(systemName: "square.on.square")) { _ in
                            owner.onOpenInNewTab?(link, true)
                        },
                        UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { _ in
                            owner.copyToPasteboard(link)
                        },
                        UIAction(title: "Share…", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                            owner.share(link)
                        },
                    ]
                    if let image = touched.image {
                        var imageItems: [UIMenuElement] = [
                            UIAction(title: "Open Image in New Tab", image: UIImage(systemName: "photo")) { _ in
                                owner.onOpenInNewTab?(image, false)
                            },
                            UIAction(title: "Copy Image Address", image: UIImage(systemName: "link")) { _ in
                                owner.copyToPasteboard(image)
                            },
                        ]
                        if ContextMenuSupport.canSaveImage(image) {
                            imageItems.append(UIAction(title: "Save Image", image: UIImage(systemName: "square.and.arrow.down")) { _ in
                                owner.saveImage(image)
                            })
                        }
                        items.append(UIMenu(title: "", options: .displayInline, children: imageItems))
                    }
                    return UIMenu(title: link.absoluteString, children: items)
                })
                completionHandler(config)
            }
        }
    }

    /// Tapping the preview opens the link in this tab, through the same
    /// path a link click takes (ENS resolution and gates included).
    func webView(
        _ webView: WKWebView,
        contextMenuForElement elementInfo: WKContextMenuElementInfo,
        willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating
    ) {
        guard let link = elementInfo.linkURL else { return }
        animator.addCompletion {
            MainActor.assumeIsolated {
                guard let owner = self.owner else { return }
                if let browserURL = BrowserURL.classify(link) {
                    owner.navigate(to: browserURL)
                } else {
                    owner.onOpenInNewTab?(link, false)
                }
            }
        }
    }

    /// getUserMedia: camera / microphone. Without this hook WebKit shows
    /// its own per-origin system prompt; with it, Freedom's prompt,
    /// remembered decisions and revocation apply (desktop parity).
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        MainActor.assumeIsolated {
            owner?.requestSitePermission(
                origin: SitePermissionStore.origin(for: origin),
                kinds: SitePermissionKind.kinds(for: type)
            ) { decisionHandler($0 == .allow ? .grant : .deny) }
        }
    }

    /// DeviceMotion / DeviceOrientation events.
    func webView(
        _ webView: WKWebView,
        requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        MainActor.assumeIsolated {
            owner?.requestSitePermission(
                origin: SitePermissionStore.origin(for: origin), kinds: [.motion]
            ) { decisionHandler($0 == .allow ? .grant : .deny) }
        }
    }
}

private final class NavDelegate: NSObject, WKNavigationDelegate {
    weak var owner: BrowserTab?

    /// Earliest navigation hook — fires before WebKit issues the
    /// request, on every main-frame navigation regardless of how it
    /// started (address bar via `webView.load`, ENS resolution, tab
    /// restore, in-page link click, JS `location.href`, history
    /// nav, reload). For `ipfs://` / `ipns://` we use it to warm
    /// the Rust reader's routing/blocks ahead of the scheme handler
    /// being asked, and to publish a navigation context the scheme
    /// handler stamps onto correlation headers.
    ///
    /// Also the chokepoint for redirecting user-initiated `.eth`-host
    /// navigations through `BrowserTab.navigate` so the trust shield
    /// and `blockUnverifiedEns` / conflict / anchorDisagreement gates
    /// apply to in-page link clicks — without this, the scheme handlers
    /// resolve ENS internally but discard the trust object.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let page = navigationAction.targetFrame?.isMainFrame == true ? navigationAction.request.url : nil
        if let url = page, MainActor.assumeIsolated({ owner?.refuses(navigationAction, url) == true }) {
            decisionHandler(.cancel)
            MainActor.assumeIsolated { owner?.resume() }
            return
        }
        // `<a download>` and other explicit download requests.
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // An EIP-681 payment link: never a page load, the wallet's Send
        // form (desktop parity). `ethereum` counts as a browser scheme so
        // it never reaches the external-app prompt below.
        if let url = navigationAction.request.url, url.scheme?.lowercased() == EthereumURI.scheme {
            decisionHandler(.cancel)
            MainActor.assumeIsolated { owner?.onEthereumURI?(url) }
            return
        }
        // A scheme the browser cannot show: never a navigation, an ask.
        if let url = navigationAction.request.url, ExternalLinks.isExternal(url) {
            decisionHandler(.cancel)
            MainActor.assumeIsolated { owner?.requestExternalOpen(url) }
            return
        }
        let type = navigationAction.navigationType
        let isInPage = page.map { url in MainActor.assumeIsolated { owner?.isInPage(url, navigationAction) == true } } ?? false
        if let url = page,
           !isInPage,
           let browserURL = BrowserURL.classify(url),
           browserURL.isName,
           type == .linkActivated
           || (type == .other || type == .reload) && MainActor.assumeIsolated({ owner?.isSent(to: url) == true })
        {
            decisionHandler(.cancel)
            MainActor.assumeIsolated { owner?.follow(browserURL, type) }
            return
        }
        // Contract-hosted apps: any main-frame `web3:` load the tab
        // hasn't fetched and staged goes through `navigate(to:)` so it
        // is fetched with provenance and gated first — a link from a
        // web page, a typed friendly URL, a restored history entry, or
        // a script on another origin setting `location`. Loads the tab
        // staged (its own `loadInWebView`, back/forward, in-app links
        // under the same origin) pass straight to the handler.
        if let url = page,
           url.scheme?.lowercased() == OnchainAppRef.scheme,
           !isInPage,
           let browserURL = BrowserURL.classify(url),
           case .onchain = browserURL
        {
            let staged = MainActor.assumeIsolated { owner?.hasStagedOnchainDocument(for: url) ?? false }
            if !staged {
                decisionHandler(.cancel)
                MainActor.assumeIsolated { owner?.follow(browserURL, type) }
                return
            }
        }
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           (scheme == "ipfs" || scheme == "ipns"),
           navigationAction.targetFrame?.isMainFrame == true
        {
            MainActor.assumeIsolated {
                owner?.triggerIpfsPreload(for: url)
                owner?.beginIpfsNavContext(for: url)
            }
        }
        if let url = page {
            MainActor.assumeIsolated {
                if type == .backForward {
                    owner?.pageGoesBack(to: url)
                } else if isInPage {
                    owner?.pageStays(for: url)
                } else {
                    owner?.pageGoes(to: url)
                }
            }
        }
        decisionHandler(.allow)
    }

    /// A response the web view cannot display (or one the server marks
    /// as an attachment) becomes a download — for http(s), the dweb
    /// scheme handlers and data URIs alike (desktop parity).
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if BrowserTab.shouldDownload(navigationResponse) {
            decisionHandler(.download)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            DownloadManager.shared.adopt(
                download, sourceURL: navigationAction.request.url, mimeType: nil, from: webView,
                ephemeral: owner?.isPrivate ?? false
            )
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        MainActor.assumeIsolated {
            DownloadManager.shared.adopt(
                download, sourceURL: navigationResponse.response.url,
                mimeType: navigationResponse.response.mimeType, from: webView,
                ephemeral: owner?.isPrivate ?? false
            )
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // Fresh EIP-6963 UUID + idempotent swarm preload per page session.
        // The page's look (theme color, bottom chrome mode) changes at
        // commit, when the next page replaces this one (`didCommit`).
        MainActor.assumeIsolated {
            owner?.pageName.starts(navigation, in: webView)
            owner?.noteNavigationStarted()
            // A page that navigates (or is navigated away) no longer waits for its dialog.
            owner?.cancelDialog()
            owner?.reinstallPreloads()
            // A navigation withdraws the departing page's prompts and
            // ends its find session.
            owner?.cancelPermissionPrompts()
            owner?.endFind()
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            owner?.refreshScriptletsAfterRedirect()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            // A new document: replies to the previous one's requests are dropped.
            owner?.bridgeGate.documentCommitted(webView.url)
            // SWIP messaging: subscriptions are page-scoped — they end
            // when the main frame commits a new document (desktop's
            // `did-navigate`), not when a navigation merely starts: one
            // that never commits (a download, a cancel) leaves the page.
            owner?.swarmBridge?.documentDidCommit()
            owner?.applySurfaceForCommittedPage()
            owner?.pageDidCommit(navigation)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        let title = webView.title ?? ""
        // WKNavigationDelegate callbacks arrive on the main thread, same
        // pattern as the KVO observers in BrowserTab.
        MainActor.assumeIsolated {
            owner?.tearDownActiveIpfsNavigation()
            owner?.noteNavigationFinished()
            // An error page is not a visit.
            if owner?.errorPageURL == url { return }
            // History / favicons see the friendly `web3://…` form.
            owner?.onNavigationFinish?(BrowserTab.presented(url), title)
            owner?.extractThemeColor()
            owner?.detectBottomChromeMode()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            owner?.tearDownActiveIpfsNavigation()
            owner?.presentLoadFailure(error)
        }
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        MainActor.assumeIsolated {
            owner?.tearDownActiveIpfsNavigation()
            owner?.pageDidFail(navigation, error)
            owner?.presentLoadFailure(error)
        }
    }

    /// Implementing this turns off WebKit's own reload after a page
    /// process death; the tab does it (`pageProcessDied`).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated {
            owner?.tearDownActiveIpfsNavigation()
            owner?.pageProcessDied()
        }
    }
}

enum ENSErrorFormatting {
    static func describe(_ error: Error) -> String {
        switch error {
        case ENSResolutionError.notFound(.noResolver):
            return "This name isn't registered on ENS."
        case ENSResolutionError.notFound(.noContenthash), ENSResolutionError.notFound(.emptyContenthash):
            return "No content set on this ENS name."
        case ENSResolutionError.notFound(.ccipDisabled):
            return "This ENS name resolves via an offchain gateway (CCIP-Read). Enable it in Settings → Advanced to load it."
        case ENSResolutionError.notFound(.emptyAddress):
            return "This name has no address record for this network."
        case ENSResolutionError.notSupportedOnChain(let system, _):
            return "\(system.label) names only resolve on Ethereum. Pick Ethereum or enter a 0x address."
        case ENSResolutionError.unsupportedChain:
            return "Name resolution isn't supported on this network."
        case ENSResolutionError.unsupportedCodec(let rawBytes, _):
            // Diagnostic: surface the first few bytes so we can tell which
            // failure mode bit (ABI-unwrap garbage vs. unrecognized codec)
            // and what the resolver actually returned.
            let preview = rawBytes.prefix(40)
                .map { String(format: "%02x", $0) }
                .joined()
            let suffix = rawBytes.count > 40 ? "…" : ""
            return "Unsupported contenthash codec. Got \(rawBytes.count)B: \(preview)\(suffix)"
        case ENSResolutionError.conflict:
            return "RPC providers disagreed on the contenthash — possible attack."
        case ENSResolutionError.anchorDisagreement:
            return "RPC providers disagreed on the anchor block — possible attack."
        case ENSResolutionError.failed(let reason):
            return "This name couldn't be looked up: \(reason)"
        case ENSResolutionError.engineEnded(.hung):
            return "Name lookups have stopped working. Close Freedom and open it again."
        case ENSResolutionError.engineEnded:
            return "Name lookups stopped for a moment. Try again."
        case TezosDomainsError.notFound(let reason):
            return "Tezos Domains: \(reason)."
        case TezosDomainsError.unsupported(let reason):
            return "This .tez name publishes a website record Freedom can't follow (\(reason))."
        case TezosDomainsError.unavailable(let reason):
            return "Couldn't reach the Tezos RPC providers (\(reason)). Check your network."
        case TezosDomainsError.notContent:
            return "This .tez name points at a regular website, not IPFS content."
        case TezosDomainsError.leadsBack:
            return "This .tez name's website leads back to the name itself."
        case OnchainAppError.unknownChain(let chainID):
            return "Chain \(chainID) isn't in your wallet's chain list. Add it in Wallet → Networks, then try again."
        case OnchainAppError.unreachable:
            return "Couldn't reach any RPC endpoint for this chain to fetch the app."
        case OnchainAppError.notAnApp(let detail):
            return "The contract did not return a valid ERC-8244 html() document on this chain (\(detail))."
        case OnchainAppError.tooLarge:
            return "The app's html() document exceeds Freedom's 8 MiB limit."
        case OnchainAppError.timedOut:
            return "Fetching the app from the chain timed out."
        default:
            return "ENS resolution failed: \(error.localizedDescription)"
        }
    }
}

extension UIViewController {
    /// The controller currently on top of this one's presentation chain.
    var topMostPresented: UIViewController {
        var top: UIViewController = self
        while let next = top.presentedViewController { top = next }
        return top
    }
}
