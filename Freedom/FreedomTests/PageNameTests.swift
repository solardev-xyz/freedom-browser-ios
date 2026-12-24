@testable import Freedom
import IPFSKit
import Network
import RadicleKit
import Synchronization
import WebKit
import XCTest

/// Every name leads elsewhere each time it is looked up. The first answer
/// is verified, the others aren't.
@MainActor
private final class Moving: ENSResolving {
    var asked: [String] = []
    var codecs: [ENSContentCodec] = []
    /// Which answers are verified.
    var verified = [1]
    var whileAsked: (() async -> Void)?
    /// From now on it is the same answer.
    var isResting = false
    var isOffline = false
    /// Names that have a website instead.
    var websites: [String: String] = [:]
    private var count = 0

    static func content(_ count: Int) -> String { String(repeating: "0", count: 63) + "\(count)" }

    func resolveContent(_ name: String) async throws -> ENSResolvedContent {
        asked.append(name)
        if isOffline { throw ENSResolutionError.failed("no network") }
        if !isResting { count += 1 }
        let count = count
        await whileAsked?()
        // As the engine writes it.
        let name = name.lowercased().precomposedStringWithCompatibilityMapping
        // A DNS name's site is an IPNS key.
        let key = name.hasSuffix(".example") ? "k51key\(count)" : nil
        let codec = key != nil ? .ipns : codecs.isEmpty ? .bzz : codecs.removeFirst()
        var page = URLComponents()
        (page.scheme, page.host) = (codec.scheme, key ?? name)
        return ENSResolvedContent(
            name: name, uri: page.url!, contentRef: key ?? Self.content(count),
            codec: codec,
            trust: ENSTrust(
                level: verified.contains(count) ? .verified : .unverified, method: .quorum, block: nil,
                agreed: [], dissented: [], queried: [], k: 3, m: 2
            )
        )
    }
}

extension Moving {
    func resolveName(_ name: String) async throws -> NameResolution {
        let content = try await resolveContent(name)
        guard let website = websites[name] else { return .content(content) }
        return .web(URL(string: website)!, trust: content.trust)
    }
}

/// Holds a lookup up until it is told otherwise, once.
@MainActor
private final class Pause {
    private(set) var isOn = false
    private var isOver = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOver else { return }
        isOn = true
        await withCheckedContinuation { waiting.append($0) }
    }

    func end() {
        isOver = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    nonisolated deinit {}
}

/// A page, what it loads and its shield rest on one answer.
@MainActor
final class PageNameTests: XCTestCase {
    private let resolver = Moving()
    private lazy var page = PageName(resolver: resolver)

    /// What the handlers serve: the page itself, or something it loads.
    private func served(
        _ name: String, asPage isPage: Bool = false, in view: WKWebView, else resolver: (any ENSResolving)? = nil
    ) async throws -> ENSResolvedContent {
        var request = URLRequest(url: URL(string: "bzz://\(name)/\(isPage ? "" : "part")")!)
        request.mainDocumentURL = URL(string: "bzz://\(name)/")
        return try await PageName.content(of: name, for: request, in: view, else: resolver ?? self.resolver)
    }

    private func open(_ name: String) async throws -> PageName.Visit {
        let visit = page.lookUp(name)
        _ = try await visit.resolution()
        page.bring(URL(string: "bzz://\(name.lowercased())/")!, visit)
        return visit
    }

    func testThePageIsWhatItsShieldIsAbout() async throws {
        let view = WKWebView()
        page.show(in: view)
        _ = try await open("Site.eth")
        let first = try await served("site.eth", asPage: true, in: view)
        XCTAssertEqual([first.contentRef, "\(first.trust.level)"], [Moving.content(1), "verified"])
        page.arrives(in: view)
        let part = try await served("site.eth", in: view)
        XCTAssertEqual(part.contentRef, Moving.content(1))
        XCTAssertEqual(resolver.asked, ["Site.eth"])

        // Another name the page loads from, and another tab with the same one.
        let other = try await served("other.eth", in: view)
        XCTAssertEqual(other.contentRef, Moving.content(2))
        let elsewhere = try await served("site.eth", in: WKWebView())
        XCTAssertEqual(elsewhere.contentRef, Moving.content(3))

        // The next visit is told what is so then. Until its page is there,
        // the last one goes on with what it was made of.
        _ = try await open("site.eth")
        for (isPage, count) in [(true, 4), (false, 1)] {
            let seen = try await served("site.eth", asPage: isPage, in: view)
            XCTAssertEqual(seen.contentRef, Moving.content(count))
        }
        page.arrives(in: view)
        let next = try await served("site.eth", in: view)
        XCTAssertEqual(next.contentRef, Moving.content(4))
        page.goesElsewhere()
        page.arrives(in: view)
        let after = try await served("site.eth", in: view)
        XCTAssertEqual(after.contentRef, Moving.content(5))
    }

    /// Back and Forward: WebKit asks for the page while its name is still
    /// being looked up.
    func testAPageAskedForEarlyWaits() async throws {
        let view = WKWebView()
        page.show(in: view)
        let pause = Pause()
        resolver.whileAsked = { await pause.wait() }
        let visit = page.lookUp("site.eth")
        page.goesBack(to: visit, in: view)
        let early = Task { try await served("site.eth", asPage: true, in: view) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(visit.outcome)
        pause.end()
        let seen = try await early.value
        XCTAssertEqual([seen.contentRef, visit.content?.contentRef], [Moving.content(1), Moving.content(1)])
        XCTAssertEqual(resolver.asked, ["site.eth"])
    }

    func testWhichAddressesArePartOfIt() async throws {
        let visit = page.lookUp("site.eth")
        XCTAssertTrue(visit.covers(URL(string: "ipfs://site.eth/")), "nobody knows yet")
        XCTAssertFalse(visit.covers(URL(string: "ipfs://other.eth/")))
        _ = try await visit.resolution()
        XCTAssertTrue(visit.covers(URL(string: "bzz://site.eth/a?b#c")))
        XCTAssertTrue(visit.covers(URL(string: "BZZ://Site.ETH")))
        for other in ["ipfs://site.eth/", "bzz://other.eth/", "bzz://a.site.eth/", "https://site.eth/", "about:blank"] {
            XCTAssertFalse(visit.covers(URL(string: other)), other)
        }
        XCTAssertFalse(visit.covers(nil))
    }

    /// The tab and the handlers ask for the same name.
    func testANameIsTheSameWhereverItIsRead() throws {
        for name in ["café.tez", "🦊.eth", "site.eth", "münchen.example"] {
            var parts = URLComponents()
            (parts.scheme, parts.host) = ("ipfs", name)
            let url = try XCTUnwrap(parts.url)
            XCTAssertEqual(BrowserURL.classify(url)?.name, name)
            XCTAssertEqual(url.ensName, name)
        }
    }

    // MARK: - What a page that came back is made of

    /// Leads where it is told to.
    private final class Site: ENSResolving {
        var host = "alice.tez"
        var content = "docs.example"
        var root = "/old"
        func resolveContent(_ name: String) async throws -> ENSResolvedContent {
            ENSResolvedContent(
                name: name, uri: URL(string: "ipns://\(host)/")!, contentRef: content, codec: .ipns,
                trust: ENSTrust(
                    level: .verified, system: .tezos, method: .quorum, block: nil, agreed: [], dissented: [], queried: [], k: 3, m: 3
                ), basePath: root
            )
        }
    }

    private final class Pages: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        var loaded: (() -> Void)?
        func webView(_: WKWebView, start task: WKURLSchemeTask) {
            task.didReceive(URLResponse(url: task.request.url!, mimeType: "text/html", expectedContentLength: 2, textEncodingName: nil))
            task.didReceive(Data("ok".utf8))
            task.didFinish()
        }
        func webView(_: WKWebView, stop _: WKURLSchemeTask) {}
        func webView(_: WKWebView, didFinish _: WKNavigation!) { loaded?() }
    }

    private func load(_ address: String, _ pages: Pages, in view: WKWebView) async {
        let isLoaded = expectation(description: address)
        pages.loaded = { isLoaded.fulfill() }
        view.load(URLRequest(url: URL(string: address)!))
        await fulfillment(of: [isLoaded], timeout: 20)
    }

    private func view(_ pages: Pages) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(pages, forURLScheme: "ipns")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = pages
        page.show(in: view)
        return view
    }

    /// The same content in another folder is another page.
    func testAWebsiteThatMovedWithinItsContent() async throws {
        let (site, pages) = (Site(), Pages())
        page = PageName(resolver: site)
        let view = view(pages)
        _ = try await open("alice.tez")
        var request = URLRequest(url: URL(string: "ipns://alice.tez/")!)
        request.mainDocumentURL = request.url
        _ = try await PageName.content(of: "alice.tez", for: request, in: view, else: site)
        await load("ipns://alice.tez/", pages, in: view)
        page.arrives(in: view)
        XCTAssertTrue(page.isCurrent)

        for (root, isCurrent) in [("/old", true), ("/new", false)] {
            site.root = root
            let visit = page.lookUp("alice.tez")
            page.goesBack(to: visit, in: view)
            page.arrives(in: view)
            XCTAssertFalse(page.isCurrent, "nobody knows yet")
            _ = try await visit.resolution()
            XCTAssertEqual(page.isCurrent, isCurrent, root)
        }
    }

    /// A DNS name's site is loaded by its key, where the address doesn't say
    /// which name led there.
    func testAKeyRemembersItsName() async throws {
        let (site, pages) = (Site(), Pages())
        (site.host, site.content) = ("k51key", "k51key")
        page = PageName(resolver: site)
        let view = view(pages)
        let key = URL(string: "ipns://k51key/")!
        _ = try await open("docs.example")
        await load("ipns://k51key/", pages, in: view)
        page.arrives(in: view)
        XCTAssertTrue(page.isCurrent)
        XCTAssertEqual(page.name(behind: key), "docs.example")
        XCTAssertNil(page.name(behind: URL(string: "ipns://k51other/")!))
        XCTAssertEqual(page.name(returningTo: key, in: view), "docs.example")

        // The key itself, without a name.
        page.goesElsewhere()
        await load("ipns://k51key/?plain", pages, in: view)
        page.arrives(in: view)
        XCTAssertNil(page.name(behind: key))
        XCTAssertNil(page.name(returningTo: view.url!, in: view))
    }

    /// Through WebKit and a real scheme handler. The first answer is for
    /// another scheme, which the handler says without asking any server.
    func testTheHandlerTakesTheTabsAnswer() async throws {
        final class Loaded: NSObject, WKNavigationDelegate {
            let done = XCTestExpectation(description: "loaded")
            func webView(_: WKWebView, didFinish _: WKNavigation!) { done.fulfill() }
        }
        resolver.codecs = [.ipfs, .bzz]
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(BzzSchemeHandler(ensResolver: resolver), forURLScheme: "bzz")
        let view = WKWebView(frame: .zero, configuration: configuration)
        let loaded = Loaded()
        view.navigationDelegate = loaded
        page.show(in: view)
        _ = try await open("🦊.eth")
        var address = URLComponents()
        (address.scheme, address.host) = ("bzz", "🦊.eth")
        view.load(URLRequest(url: try XCTUnwrap(address.url)))
        await fulfillment(of: [loaded.done], timeout: 20)
        XCTAssertEqual(resolver.asked, ["🦊.eth"], "the answer the tab has")
        let text = try await view.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(text?.contains("ipfs") == true, text ?? "")
        XCTAssertEqual(view.url?.nameHost, "🦊.eth")
    }

    // MARK: - A name beside an address

    func testTheSealIsForWhatWasVerified() throws {
        let names: [(AddressName, seal: Bool, spoken: String)] = [
            (.primary("a.eth", .verified), true, "a.eth, verified primary name"),
            (.primary("a.eth", .userConfigured), false, "a.eth, primary name according to your own server"),
            (.primary("a.eth", .unverified), false, "a.eth, unverified primary name"),
            (.entered("a.eth", .verified), true, "a.eth, verified name"),
            (.entered("a.eth", .userConfigured), false, "a.eth, name according to your own server"),
            (.entered("a.eth", .unverified), false, "a.eth, unverified name"),
            (.claimed("a.eth"), false, "Unverified primary name claim: a.eth"),
            (.claimed(nil), false, "Unverified primary name claim: unknown"),
        ]
        for (name, hasSeal, spoken) in names {
            let label = try XCTUnwrap(name.label)
            XCTAssertEqual(label.symbol == "checkmark.seal.fill", hasSeal, spoken)
            XCTAssertEqual(label.color == .green, hasSeal, spoken)
            XCTAssertEqual(label.spoken, spoken)
        }
        XCTAssertNil(AddressName.none.label)
    }
}

/// The same in a tab, with pages from a node that has whatever it is asked
/// for.
/// Sends whoever asks for `/moved` on to another host, after a moment.
private final class RedirectingServer: @unchecked Sendable {
    private let listener: NWListener
    private let seen = Mutex<[String]>([])
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var targets: [String] { seen.withLock(\.self) }

    init() async throws {
        listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first ?? ""
                let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                self?.answer(target, on: connection)
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                done.resume()
            }
            listener.start(queue: .global())
        }
    }

    private func answer(_ target: String, on connection: NWConnection) {
        seen.withLock { $0.append(target) }
        let to = URLComponents(string: target)?.queryItems?.first { $0.name == "to" }?.value
        let head: String
        var body = "<html><body>\(target)</body></html>"
        if target.hasPrefix("/moved"), let to {
            head = "302 Found\r\nLocation: http://localhost:\(port)\(to)"
            body = ""
        } else {
            if target == "/script" { body = "<html><script>location.replace('bzz://third.eth/')</script></html>" }
            head = "200 OK\r\nContent-Type: text/html"
        }
        let answer = "HTTP/1.1 \(head)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        DispatchQueue.global().asyncAfter(deadline: .now() + (to == nil ? 0 : 0.3)) {
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    func stop() { listener.cancel() }
}

@MainActor
final class NamedPageTabTests: XCTestCase {
    /// Stands in for the node's gateway. A page says which content it is.
    private final class Gateway: URLProtocol, @unchecked Sendable {
        override static func canInit(with request: URLRequest) -> Bool { request.url?.port == BzzSchemeHandler.beeAPIPort }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let content = request.url!.pathComponents.dropFirst(2).first ?? ""
            let page = request.url!.lastPathComponent
            if page == "slow" || page == "slow-again" && content != Moving.content(1) { return }
            if page == "late" { Thread.sleep(forTimeInterval: 0.9) }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("<html><body>\(content)</body></html>".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private let resolver = Moving()
    private var tab: BrowserTab!
    private var makeTab: ((WKWebViewConfiguration?, Bool) -> BrowserTab)!
    private var settings: SettingsStore!
    private var keep: [Any] = []

    override func setUp() async throws {
        URLProtocol.registerClass(Gateway.self)
        let stack = try ChainStackBundle()
        stack.settings.blockUnverifiedEns = false
        let swarm = try await SwarmBridgeTestFixture()
        let wallet = try makeWalletServices(vault: swarm.vault, bundle: stack)
        let radicle = RadicleNode()
        let permissions = try inMemoryContainer(for: RadiclePermission.self)
        settings = stack.settings
        let services = RadicleServices(
            node: radicle, permissionStore: RadiclePermissionStore(context: permissions.mainContext),
            seedTracker: RadicleSeedTracker(node: radicle), nodeFailureReason: { nil }
        )
        makeTab = { [resolver] popup, isPrivate in
            BrowserTab(
                isPrivate: isPrivate, popupConfiguration: popup, ensResolver: resolver, settings: stack.settings,
                wallet: wallet.services, swarm: swarm.services, radicle: services,
                adblock: AdblockService(settings: stack.settings), ipfs: IPFSNode()
            )
        }
        tab = makeTab(nil, false)
        keep = [stack, swarm, wallet, permissions, wallet.services.permissionStore]
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(Gateway.self)
        tab.stop()
        (tab, makeTab) = (nil, nil)
        keep = []
    }

    private func text() async -> String? { try? await tab.webView.evaluateJavaScript("document.body.innerText") as? String }

    private func shows(_ address: String, _ content: Int, line: UInt = #line) async {
        let giveUp = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < giveUp {
            if !tab.webView.isLoading, tab.webView.url?.absoluteString == address, await text() == Moving.content(content) { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let seen = await text()
        XCTFail("\(tab.webView.url?.absoluteString ?? "nowhere"): \(seen ?? "nothing")", line: line)
    }

    private func until(_ note: String, line: UInt = #line, _ condition: (BrowserTab) -> Bool) async {
        let giveUp = ContinuousClock.now + .seconds(15)
        while !condition(tab), ContinuousClock.now < giveUp { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(tab), note, line: line)
    }

    private func script(_ source: String) async { _ = try? await tab.webView.evaluateJavaScript(source) }

    private func open(_ name: String, _ path: String = "/") { tab.navigate(to: .ens(name: name, path: path, codec: nil)) }

    /// What something the page loads is made of.
    private func part(of tab: BrowserTab? = nil) async throws -> String? {
        try await (tab ?? self.tab).webView.callAsyncJavaScript(
            "return (await (await fetch('/part')).text()).match(/0+[0-9]+/)[0]", contentWorld: .page
        ) as? String
    }

    func testTheShieldGoesWithThePage() async throws {
        tab.navigate(to: .ens(name: "site.eth", path: "/", codec: nil))
        await shows("bzz://site.eth/", 1)
        XCTAssertEqual(tab.currentTrust?.level, .verified)
        let part = try await tab.webView.callAsyncJavaScript(
            "return await (await fetch('/part')).text()", contentWorld: .page
        ) as? String
        XCTAssertTrue(part?.contains(Moving.content(1)) == true, part ?? "")
        XCTAssertEqual(resolver.asked, ["site.eth"])

        // A script may send the tab to a name nobody has looked up.
        _ = try? await tab.webView.evaluateJavaScript("location.href = 'bzz://other.eth/'")
        await shows("bzz://other.eth/", 2)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        // But within the page it stays with what the shield is about.
        _ = try? await tab.webView.evaluateJavaScript("location.href = '/more'")
        await shows("bzz://other.eth/more", 2)
        XCTAssertEqual(resolver.asked, ["site.eth", "other.eth"])

        // WebKit has this one as it was left. The shield is about what the
        // name leads to now, so that is what must be shown.
        tab.goBack()
        await shows("bzz://other.eth/", 3)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        XCTAssertEqual(resolver.asked, ["site.eth", "other.eth", "other.eth"])
        // Where nothing has changed, it comes back as it was.
        _ = try? await tab.webView.evaluateJavaScript("window.isKept = true")
        resolver.isResting = true
        tab.goForward()
        await shows("bzz://other.eth/more", 3)
        tab.goBack()
        await shows("bzz://other.eth/", 3)
        let isKept = try? await tab.webView.evaluateJavaScript("window.isKept === true") as? Bool
        XCTAssertEqual(isKept, true)

        // Elsewhere, it says nothing.
        _ = try? await tab.webView.evaluateJavaScript("location.href = 'about:blank'")
        await until("elsewhere") { $0.webView.url?.scheme == "about" && !$0.webView.isLoading }
        XCTAssertNil(tab.currentTrust)
    }
    /// From a page without a name, and back again after another one.
    func testAScriptThatLeadsToAName() async throws {
        tab.navigate(to: .web(URL(string: "about:blank")!))
        await until("empty") { $0.webView.url?.scheme == "about" && !$0.webView.isLoading }
        await script("location.href = 'bzz://site.eth/'")
        await shows("bzz://site.eth/", 1)
        XCTAssertEqual(tab.currentTrust?.level, .verified)
        await script("location.href = 'about:blank'")
        await until("empty") { $0.webView.url?.scheme == "about" && !$0.webView.isLoading }
        await script("location.href = 'bzz://site.eth/again'")
        await shows("bzz://site.eth/again", 2)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        XCTAssertEqual(resolver.asked, ["site.eth", "site.eth"])
        // A page may load itself again. It is the same visit.
        await script("window.isOld = true; location.reload()")
        try await Task.sleep(for: .milliseconds(300))
        await shows("bzz://site.eth/again", 2)
        let isOld = try? await tab.webView.evaluateJavaScript("window.isOld === true") as? Bool
        XCTAssertEqual(isOld, false)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        XCTAssertEqual(resolver.asked.count, 2)
    }

    private func openTwo() async {
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        open("other.eth")
        await shows("bzz://other.eth/", 2)
    }

    /// The answer comes when its page is gone again.
    func testALateAnswerIsNotAboutTheNextPage() async throws {
        await openTwo()
        for blocks in [false, true] {
            settings.blockUnverifiedEns = blocks
            let count = resolver.asked.count
            let hasAnswered = expectation(description: "answered")
            resolver.whileAsked = {
                try? await Task.sleep(for: .milliseconds(700))
                hasAnswered.fulfill()
            }
            tab.goBack()
            await until("back") {
                self.resolver.asked.count == count + 1 && $0.webView.url?.host() == "site.eth" && !$0.webView.isLoading
            }
            XCTAssertNil(tab.currentTrust, "nothing is known yet")
            await script("location.href = 'about:blank'")
            await until("elsewhere") { $0.webView.url?.scheme == "about" && !$0.webView.isLoading }
            await fulfillment(of: [hasAnswered], timeout: 5)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertNil(tab.currentTrust)
            XCTAssertNil(tab.pendingGate)
        }
    }

    func testAPageThatComesBackOnAnotherTransport() async throws {
        await openTwo()
        resolver.codecs = [.ipfs]
        tab.goBack()
        await until("a gate") { $0.pendingGate != nil }
        XCTAssertEqual(tab.pendingGate, .codecMismatch(name: "site.eth", path: "/", requested: .bzz, resolved: .ipfs))
        XCTAssertEqual(tab.webView.url?.absoluteString, "bzz://site.eth/")
        XCTAssertNil(tab.currentTrust)
    }

    /// The page is there again, but the user has asked for another one.
    func testWhatIsAskedForLastGoesFirst() async throws {
        await openTwo()
        settings.blockUnverifiedEns = true
        for wants in [false, true] {
            let pause = Pause()
            resolver.whileAsked = { await pause.wait() }
            tab.goBack()
            await until("back") { pause.isOn && $0.webView.url?.host() == "site.eth" && !$0.webView.isLoading }
            resolver.whileAsked = nil
            open("third.eth")
            await until("a gate") { $0.pendingGate != nil }
            let gate = tab.pendingGate
            pause.end()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(tab.pendingGate, gate)
            guard wants else {
                // Now it is that page's turn.
                tab.dismissGate()
                XCTAssertNotNil(tab.pendingGate)
                XCTAssertNotEqual(tab.pendingGate, gate)
                XCTAssertEqual(tab.webView.url?.host(), "site.eth")
                tab.dismissGate()
                await until("other") { $0.webView.url?.host() == "other.eth" && !$0.webView.isLoading }
                continue
            }
            tab.continuePastGate()
            await until("third") { $0.webView.url?.host() == "third.eth" && !$0.webView.isLoading }
            XCTAssertNil(tab.pendingGate)
            XCTAssertEqual(tab.currentTrust?.level, .unverified)
        }
    }

    /// Whoever refuses a page that came back is taken to the one they left
    /// for it, and home if they refuse that too.
    func testAPageThatIsRefused() async throws {
        open("first.eth")
        await shows("bzz://first.eth/", 1)
        open("site.eth")
        await shows("bzz://site.eth/", 2)
        open("other.eth")
        await shows("bzz://other.eth/", 3)
        settings.blockUnverifiedEns = true
        tab.goBack()
        await until("a gate") { $0.pendingGate != nil }
        XCTAssertEqual(tab.webView.url?.host(), "site.eth")
        tab.dismissGate()
        await until("the same again") { $0.pendingGate != nil && $0.webView.url?.host() == "other.eth" }
        XCTAssertTrue(tab.hasNavigated)
        tab.dismissGate()
        XCTAssertFalse(tab.hasNavigated)
    }

    /// What it pushes over the page they left can't keep them from there.
    func testAPageThatIsRefusedAfterItPushed() async throws {
        open("shop.example")
        await until("a key") { $0.webView.url?.scheme == "ipns" && $0.currentTrust != nil }
        for (left, path) in [("other.eth", "/article"), ("shop.example", "/")] {
            settings.blockUnverifiedEns = false
            resolver.verified = []
            open("site.eth")
            await until("site") { $0.webView.url?.host() == "site.eth" && $0.currentTrust != nil && !$0.isLoading }
            open(left, path)
            await until(left) { $0.webView.url?.host() != "site.eth" && $0.currentTrust != nil && !$0.isLoading }
            settings.blockUnverifiedEns = true
            tab.goBack()
            await until("a question") { $0.pendingGate != nil }
            await script("history.pushState(1, '', '/pushed')")
            XCTAssertTrue(tab.webView.backForwardList.forwardList.isEmpty)
            // That page may have to be asked about as well.
            tab.dismissGate()
            await until("another question") { $0.pendingGate != nil && $0.addressURL?.host() != "site.eth" }
            XCTAssertEqual(resolver.asked.last, left)
            XCTAssertEqual(tab.addressURL?.path(), path)
            // Nobody has to go round in circles.
            tab.dismissGate()
            await until("the first again") { $0.pendingGate != nil && $0.addressURL?.host() == "site.eth" }
            tab.dismissGate()
            XCTAssertNil(tab.pendingGate)
            XCTAssertFalse(tab.hasNavigated)
        }
    }

    /// The gate a new visit gets, over the page.
    func testAPageThatComesBackUnverified() async throws {
        await openTwo()
        settings.blockUnverifiedEns = true
        tab.goBack()
        await until("a gate") { $0.pendingGate != nil }
        XCTAssertNil(tab.currentTrust)
        let old = await text()
        XCTAssertEqual(old, Moving.content(1))
        tab.continuePastGate()
        await shows("bzz://site.eth/", 3)
        XCTAssertNil(tab.pendingGate)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        XCTAssertEqual(tab.webView.backForwardList.forwardList.count, 1, "it kept its place")

        tab.goForward()
        await until("a gate") { $0.pendingGate != nil }
        // To look elsewhere and come back changes nothing about it.
        let gate = tab.pendingGate
        open("third.eth")
        await until("another gate") { $0.pendingGate != nil && $0.pendingGate != gate }
        tab.dismissGate()
        XCTAssertEqual(tab.pendingGate, gate)
        XCTAssertEqual(tab.webView.url?.host(), "other.eth")
        tab.dismissGate()
        await until("back") { $0.webView.url?.host() == "site.eth" && $0.pendingGate != nil }
    }

    /// Behind the gate, the page is what it was, and so is all it loads.
    func testAPageThatIsAskedAboutFirst() async throws {
        settings.blockUnverifiedEns = true
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        for wants in [false, true] {
            open("site.eth", "/next")
            await until("a gate") { $0.pendingGate != nil }
            XCTAssertNil(tab.currentTrust)
            let before = try await part()
            XCTAssertEqual(before, Moving.content(1))
            guard wants else {
                tab.dismissGate()
                XCTAssertEqual(tab.currentTrust?.level, .verified, "it is still there")
                XCTAssertTrue(tab.hasNavigated)
                continue
            }
            tab.continuePastGate()
            await shows("bzz://site.eth/next", 3)
            XCTAssertEqual(tab.currentTrust?.level, .unverified)
            let after = try await part()
            XCTAssertEqual(after, Moving.content(3))
        }
    }

    /// It isn't known where its name leads now. The page still is what it
    /// was, and goes on loading from that.
    func testAPageThatComesBackWhileItsNameCannotBeLookedUp() async throws {
        await openTwo()
        resolver.isOffline = true
        tab.goBack()
        await shows("bzz://site.eth/", 1)
        await until("looked up") { _ in self.resolver.asked.count == 3 }
        let part = try await part()
        XCTAssertEqual(part, Moving.content(1))
        XCTAssertNil(tab.currentTrust)
        XCTAssertNil(tab.pendingGate)
        // To load it again needs an answer, and gets its own.
        resolver.isOffline = false
        await script("location.reload()")
        await shows("bzz://site.eth/", 3)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
    }

    func testAPageThatNeverComes() async throws {
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        // It may be that another one is asked for before it is stopped.
        for asksMore in [false, true] {
            open("site.eth", "/slow")
            await until("on its way") { $0.webView.url?.path() == "/slow" && $0.isLoading }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertNil(tab.currentTrust, "the old page is still there, under the new address")
            let pause = Pause()
            if asksMore {
                resolver.whileAsked = { await pause.wait() }
                open("other.eth")
                await until("asked") { _ in pause.isOn }
            }
            tab.stop()
            await until("stopped") { $0.webView.url?.path() == "/" && $0.currentTrust != nil }
            pause.end()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(tab.currentTrust?.level, .verified, "about the page that is still there")
            XCTAssertEqual(tab.displayURL?.absoluteString, "bzz://site.eth/")
            let part = try await part()
            XCTAssertEqual(part, Moving.content(1))
        }
    }

    /// Until the new page is there, the address is about both.
    func testAPageThatTakesItsOwnPlace() async throws {
        resolver.verified = [2]
        open("site.eth", "/slow-again")
        await shows("bzz://site.eth/slow-again", 1)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        tab.reload()
        await until("on its way") { _ in self.resolver.asked.count == 2 && self.tab.ensStatus == .idle }
        try await Task.sleep(for: .milliseconds(200))
        let old = await text()
        XCTAssertEqual(old, Moving.content(1))
        XCTAssertNil(tab.currentTrust)
        tab.stop()
        await until("stopped") { $0.currentTrust != nil }
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
    }

    /// WebKit doesn't load a page for a place in the one it has.
    func testAPlaceInThePage() async throws {
        resolver.verified = [2]
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        for blocks in [false, true] {
            settings.blockUnverifiedEns = blocks
            let content = blocks ? 3 : 2
            open("site.eth", "/#\(content)")
            if blocks {
                await until("a gate") { $0.pendingGate != nil }
                tab.continuePastGate()
            }
            await shows("bzz://site.eth/#\(content)", content)
            XCTAssertEqual(tab.currentTrust?.level, blocks ? .unverified : .verified)
            let part = try await part()
            XCTAssertEqual(part, Moving.content(content))
        }
        // The same site: the page stays, and is as sure as the new answer.
        settings.blockUnverifiedEns = false
        resolver.isResting = true
        resolver.verified = [3]
        await script("window.isKept = true")
        open("site.eth", "/#place")
        await shows("bzz://site.eth/#place", 3)
        await until("sure") { $0.currentTrust?.level == .verified }
        let isKept = try? await tab.webView.evaluateJavaScript("window.isKept === true") as? Bool
        XCTAssertEqual(isKept, true)
        // A page's own link to one changes nothing.
        await script("location.hash = 'more'")
        await shows("bzz://site.eth/#more", 3)
        XCTAssertEqual(tab.currentTrust?.level, .verified)
        XCTAssertEqual(resolver.asked.count, 4)
    }

    /// WebKit goes by how an address is written.
    func testAPlaceInAnotherPage() async throws {
        var count = 0
        for byScript in [false, true] {
            for (first, second, isAnother) in [
                ("/docs", "/docs/#chapter", true), ("/%61", "/a#chapter", true), ("/a?b", "/a#chapter", true),
                ("/docs#chapter", "/docs", true), ("/docs", "/docs#", false), ("/docs#chapter", "/docs#chapter", !byScript),
            ] {
                count += 1
                let note = "\(first) \(second) \(byScript)"
                resolver.verified = [count, count + 1]
                open("site.eth", first)
                await shows("bzz://site.eth\(first)", count)
                await script("window.isKept = true")
                if byScript {
                    await script("location.href = '\(second)'")
                } else {
                    resolver.isResting = !isAnother
                    if isAnother { count += 1 }
                    open("site.eth", second)
                }
                try await Task.sleep(for: .milliseconds(200))
                await shows("bzz://site.eth\(second)", count)
                await until(note) { $0.currentTrust?.level == .verified }
                let part = try await part()
                XCTAssertEqual(part, Moving.content(count), note)
                let isKept = try? await tab.webView.evaluateJavaScript("window.isKept === true") as? Bool
                XCTAssertEqual(isKept, !isAnother, note)
                resolver.isResting = false
            }
        }
    }

    /// What the user is asked, and what they asked for, is about the page
    /// they named. The one behind it has no say in that.
    func testAPageBehindAQuestion() async throws {
        await openTwo()
        settings.blockUnverifiedEns = true
        open("third.eth", "/article")
        await until("a question") { $0.pendingGate != nil }
        let gate = tab.pendingGate
        XCTAssertEqual(tab.addressURL?.absoluteString, "bzz://third.eth/article")
        XCTAssertEqual(tab.displayURL?.absoluteString, "bzz://other.eth/", "for all that acts for the page")
        for source in ways + ["location.href = 'about:blank'"] {
            await script(source)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(tab.pendingGate, gate, source)
            XCTAssertEqual(tab.addressURL?.host(), "third.eth", source)
            XCTAssertEqual(tab.webView.url?.absoluteString, "bzz://other.eth/", source)
        }
        // This needs no leave.
        await script("history.pushState(1, '', '/pushed')")
        XCTAssertEqual(tab.pendingGate, gate)
        XCTAssertEqual(tab.addressURL?.host(), "third.eth")
        XCTAssertEqual(resolver.asked, ["site.eth", "other.eth", "third.eth"])
        tab.continuePastGate()
        await until("third") { $0.webView.url?.host() == "third.eth" && $0.currentTrust != nil }
        let shown = await text()
        let part = try await part()
        XCTAssertEqual(shown, part)
        XCTAssertEqual(tab.addressURL, tab.displayURL)
    }

    /// How a page goes elsewhere by itself.
    private let ways = [
        "location.href = 'bzz://fourth.eth/'", "location.href = '/more'", "history.back()", "history.go(-1)", "location.reload()",
        "{ const link = document.createElement('a'); link.href = 'bzz://fourth.eth/'; document.body.append(link); link.click() }",
        "{ const form = document.createElement('form'); form.action = '/form'; document.body.append(form); form.submit() }",
        "document.head.innerHTML = '<meta http-equiv=refresh content=0>'",
    ]

    /// The user has their finger on the page.
    private func touch() { (tab.webView as? FreedomWebView)?.onTouch?() }

    /// The same while it is still looked up.
    func testAPageThatDoesNotWait() async throws {
        await openTwo()
        for (count, source) in ways.enumerated() {
            let blocks = count % 2 == 0
            settings.blockUnverifiedEns = blocks
            touch()
            let pause = Pause()
            resolver.whileAsked = { await pause.wait() }
            open("third.eth")
            await until("asked") { _ in pause.isOn }
            await script(source)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(tab.addressURL?.host(), "third.eth", source)
            XCTAssertEqual(tab.webView.url?.absoluteString, "bzz://other.eth/", source)
            pause.end()
            if blocks {
                await until("a question") { $0.pendingGate != nil }
                XCTAssertEqual(tab.addressURL?.host(), "third.eth")
                tab.continuePastGate()
            }
            await until("third") { $0.webView.url?.host() == "third.eth" && $0.currentTrust != nil }
            settings.blockUnverifiedEns = false
            open("other.eth")
            await until("other") { $0.webView.url?.host() == "other.eth" && $0.currentTrust != nil }
        }
        XCTAssertFalse(resolver.asked.contains("fourth.eth"))
    }

    /// And while its page is on its way, which WebKit gives up for whatever
    /// the old one wants.
    func testAPageThatGetsInTheWay() async throws {
        await openTwo()
        for source in ways + ["location.hash = 'part'"] {
            touch()
            await script("setTimeout(() => \(source.hasPrefix("{") ? source : "{ \(source) }"), 400)")
            open("third.eth", "/late")
            await until("third: " + source) { $0.webView.url?.absoluteString == "bzz://third.eth/late" && $0.currentTrust != nil && !$0.isLoading }
            let shown = await text()
            let part = try await part()
            XCTAssertEqual(shown, part, source)
            open("other.eth")
            await until("other") { $0.webView.url?.absoluteString == "bzz://other.eth/" && $0.currentTrust != nil && !$0.isLoading }
        }
        XCTAssertFalse(resolver.asked.contains("fourth.eth"))
        // Stop ends it. After that the page may go again.
        await script("setTimeout(() => { location.href = 'bzz://fourth.eth/' }, 500)")
        open("third.eth", "/slow")
        await until("on its way") { $0.webView.url?.path() == "/slow" && $0.isLoading }
        tab.stop()
        await until("fourth") { $0.webView.url?.host() == "fourth.eth" && $0.currentTrust != nil }
    }

    /// It can't have the tab ask for ever.
    func testAPageThatKeepsGettingInTheWay() async throws {
        let server = try await RedirectingServer()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        for source in ["location.href = '/article'", "history.go(0)"] {
            for times in [2, 20] {
                tab.navigate(to: .web(try XCTUnwrap(URL(string: base + "/first"))))
                await until("first") { $0.webView.url?.path() == "/first" && !$0.isLoading }
                await script("for (let count = 1; count <= \(times); count++) setTimeout(() => { \(source) }, 200 * count)")
                let before = server.targets.count
                tab.navigate(to: .web(try XCTUnwrap(URL(string: base + "/late?to=nowhere"))))
                let isLate = times == 2
                let end = isLate ? "/late" : source.contains("article") ? "/article" : "/first"
                try await Task.sleep(for: .milliseconds(600))
                await until(end) { $0.webView.url?.path() == end && !$0.isLoading }
                let shown = await text()
                XCTAssertEqual(shown, isLate ? "/late?to=nowhere" : end)
                XCTAssertEqual(tab.addressURL?.path(), end)
                let asked = server.targets.dropFirst(before).filter { $0.hasPrefix("/late") }.count
                XCTAssertLessThanOrEqual(asked, isLate ? 3 : 4, source)
            }
        }
    }

    /// Where a server sends the tab on, that is what the user asked for.
    func testARedirect() async throws {
        let server = try await RedirectingServer()
        defer { server.stop() }
        let base = "http://127.0.0.1:\(server.port)"
        for (path, end) in [
            ("/moved?to=/landed", "/landed"), ("/moved?to=/landed%23part", "/landed#part"), ("/moved?to=/landed#part", "/landed#part"),
            ("/moved?to=/a%2520b?c=d", "/a%20b?c=d"), ("/moved?to=/moved%3Fto=/landed", "/landed"),
        ] {
            for from in ["bzz://site.eth/", base + "/first"] {
                if from.hasPrefix("bzz") { open("site.eth") } else { tab.navigate(to: .web(URL(string: from)!)) }
                await until(from) { $0.webView.url?.absoluteString == from && !$0.isLoading }
                await script("setTimeout(() => { location.href = '/more' }, 150)")
                tab.navigate(to: .web(try XCTUnwrap(URL(string: base + path))))
                let goals = [base + end, "http://localhost:\(server.port)" + end]
                await until(path) { goals.contains($0.webView.url?.absoluteString ?? "") && !$0.isLoading }
            }
        }
        // To a name.
        for from in ["bzz://site.eth/", base + "/first"] {
            if from.hasPrefix("bzz") { open("site.eth") } else { tab.navigate(to: .web(URL(string: from)!)) }
            await until(from) { $0.webView.url?.absoluteString == from && !$0.isLoading }
            tab.navigate(to: .web(try XCTUnwrap(URL(string: base + "/script"))))
            await until("a name") { $0.webView.url?.absoluteString == "bzz://third.eth/" && $0.currentTrust != nil && !$0.isLoading }
        }
    }

    /// What the user does on the page is something else.
    func testATapWhileAnotherPageIsOnItsWay() async throws {
        await openTwo()
        let link = { (address: String) in "{ const link = document.createElement('a'); link.href = '\(address)'; document.body.append(link); link.click() }" }
        let cases: [(String, String)] = [
            (link("bzz://fourth.eth/"), "bzz://fourth.eth/"), (link("/more"), "bzz://other.eth/more"), ("history.back()", "bzz://site.eth/"),
            (link("#chapter"), "bzz://other.eth/#chapter"),
            ("{ const form = document.createElement('form'); form.action = '/form'; document.body.append(form); form.requestSubmit() }",
             "bzz://other.eth/form?"),
        ]
        for (source, goal) in cases {
            for isLoading in [false, true] {
                open("site.eth")
                await until("site") { $0.webView.url?.absoluteString == "bzz://site.eth/" && $0.currentTrust != nil && !$0.isLoading }
                open("other.eth")
                await until("other") { $0.webView.url?.absoluteString == "bzz://other.eth/" && $0.currentTrust != nil && !$0.isLoading }
                let pause = Pause()
                if !isLoading { resolver.whileAsked = { await pause.wait() } }
                open("third.eth", "/late")
                await until("on its way") { isLoading ? $0.isLoading && $0.ensStatus == .idle : pause.isOn }
                try await Task.sleep(for: .milliseconds(200))
                touch()
                resolver.whileAsked = nil
                await script(source)
                await until(goal) { $0.webView.url?.absoluteString == goal && $0.currentTrust != nil && !$0.isLoading }
                pause.end()
                try await Task.sleep(for: .milliseconds(isLoading ? 900 : 200))
                XCTAssertEqual(tab.webView.url?.absoluteString, goal)
                XCTAssertEqual(tab.addressURL?.absoluteString, goal)
            }
        }
    }

    /// The page the user is asked about after Back waits for them too.
    func testAPageThatComesBackAndDoesNotWait() async throws {
        await openTwo()
        settings.blockUnverifiedEns = true
        for wants in [false, true] {
            tab.goBack()
            await until("a question") { $0.pendingGate != nil && $0.webView.url?.host() == "site.eth" }
            let gate = tab.pendingGate
            for source in ways + ["history.forward()"] {
                await script(source)
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(tab.pendingGate, gate, source)
                XCTAssertEqual(tab.webView.url?.absoluteString, "bzz://site.eth/", source)
            }
            guard wants else {
                resolver.verified = [resolver.asked.count + 1]
                tab.dismissGate()
                await until("other") { $0.webView.url?.host() == "other.eth" && $0.currentTrust != nil }
                XCTAssertNil(tab.pendingGate)
                continue
            }
            tab.continuePastGate()
            await until("site") { $0.webView.url?.host() == "site.eth" && $0.currentTrust != nil }
            XCTAssertEqual(tab.webView.backForwardList.forwardList.count, 1)
        }
        XCTAssertFalse(resolver.asked.contains("fourth.eth"))
    }

    /// The button is about what the address bar names.
    func testReloadingAQuestion() async throws {
        await openTwo()
        settings.blockUnverifiedEns = true
        open("third.eth", "/article")
        await until("a question") { $0.pendingGate != nil }
        resolver.verified = [4]
        tab.reload()
        await shows("bzz://third.eth/article", 4)
        XCTAssertNil(tab.pendingGate)
    }

    /// Events are for the page that is there.
    func testWhoHearsOfEvents() async throws {
        let permissions = try XCTUnwrap(keep.last as? PermissionStore)
        permissions.grant(origin: "third.eth", account: "0x1111111111111111111111111111111111111111")
        func heard() async throws -> Int? {
            NotificationCenter.default.post(name: .walletActiveChainChanged, object: nil, userInfo: ["chainID": 100])
            try await Task.sleep(for: .milliseconds(100))
            return try await tab.webView.evaluateJavaScript("window.heard") as? Int
        }
        let listen = "window.heard = 0; window.ethereum.on('chainChanged', () => window.heard++)"
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        await script(listen)
        settings.blockUnverifiedEns = true
        let pause = Pause()
        resolver.whileAsked = { await pause.wait() }
        open("third.eth", "/late")
        await until("asked") { _ in pause.isOn }
        var count = try await heard()
        XCTAssertEqual(count, 0, "looked up")
        pause.end()
        await until("a question") { $0.pendingGate != nil }
        count = try await heard()
        XCTAssertEqual(count, 0, "asked about")
        tab.continuePastGate()
        await until("on its way") { $0.webView.url?.host() == "third.eth" }
        try await Task.sleep(for: .milliseconds(200))
        count = try await heard()
        XCTAssertEqual(count, 0, "on its way")
        await shows("bzz://third.eth/late", 2)
        await script(listen)
        // It goes on hearing of them while the next one is looked up.
        let next = Pause()
        resolver.whileAsked = { await next.wait() }
        open("site.eth")
        await until("asked") { _ in next.isOn }
        count = try await heard()
        XCTAssertEqual(count, 1)
        next.end()
    }

    /// WebKit comes to the first of two only when the second is asked for.
    func testOneAfterTheOther() async throws {
        for blocks in [false, true] {
            settings.blockUnverifiedEns = false
            open("site.eth")
            await until("site") { $0.webView.url?.host() == "site.eth" && $0.currentTrust != nil }
            open("other.eth")
            await until("other") { $0.webView.url?.host() == "other.eth" && $0.currentTrust != nil }
            settings.blockUnverifiedEns = blocks
            tab.goBack()
            open("third.eth")
            if blocks {
                await until("a question") { $0.pendingGate != nil }
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(tab.addressURL?.host(), "third.eth")
                tab.continuePastGate()
            }
            await until("third") { $0.webView.url?.host() == "third.eth" && $0.currentTrust != nil }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(tab.webView.url?.host(), "third.eth")
            XCTAssertNil(tab.pendingGate)
        }
        // A page that is busy holds both up.
        settings.blockUnverifiedEns = false
        let count = resolver.asked.count
        for goesBack in [false, true] {
            tab.webView.evaluateJavaScript("for (let end = Date.now() + 1200; Date.now() < end;) {}", completionHandler: nil)
            if goesBack { tab.goBack() } else { open("fourth.eth") }
            try await Task.sleep(for: .milliseconds(300))
            open("fifth.eth")
            await until("fifth") { $0.webView.url?.host() == "fifth.eth" && $0.currentTrust != nil }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(tab.webView.url?.host(), "fifth.eth")
            let shown = await text()
            let part = try await part()
            XCTAssertEqual(shown, part)
        }
        XCTAssertEqual(Array(resolver.asked.dropFirst(count)), ["fourth.eth", "fifth.eth", "fifth.eth"])
        // Two pages of one site.
        for (paths, end) in [
            (["/first", "/last"], "/last"), (["/a", "/b", "/a"], "/a"), (["", "/last?a=b%20c#%C3%BC"], "/last?a=b%20c#%C3%BC"),
            (["/post", "/docs/../post"], "/post"), (["/a/", "/b", "/../a/b/%2e%2E"], "/a/"), (["/a//", "/a/.//./"], "/a//"),
        ] {
            tab.webView.evaluateJavaScript("for (let end = Date.now() + 1200; Date.now() < end;) {}", completionHandler: nil)
            for path in paths {
                open("sixth.eth", path)
                try await Task.sleep(for: .milliseconds(250))
            }
            await until(end) { $0.webView.url?.absoluteString == "bzz://sixth.eth" + end && $0.currentTrust != nil && !$0.isLoading }
            let shown = await text()
            let part = try await part()
            XCTAssertEqual(shown, part)
            open("fifth.eth")
            await until("fifth") { $0.webView.url?.host() == "fifth.eth" && $0.currentTrust != nil && !$0.isLoading }
        }
        // The second may be a name that leads nowhere.
        tab.webView.evaluateJavaScript("for (let end = Date.now() + 1200; Date.now() < end;) {}", completionHandler: nil)
        open("sixth.eth")
        try await Task.sleep(for: .milliseconds(300))
        resolver.isOffline = true
        open("seventh.eth")
        await until("an error page") {
            $0.webView.url?.absoluteString == "ens://seventh.eth/" && !$0.webView.isLoading && $0.ensStatus != .idle
        }
        try await Task.sleep(for: .milliseconds(300))
        let shown = await text()
        XCTAssertTrue(shown?.contains("no network") == true, shown ?? "")
        XCTAssertNil(tab.currentTrust)
    }

    /// Back is what the user asked for last.
    func testBackFromAQuestion() async throws {
        await openTwo()
        settings.blockUnverifiedEns = true
        resolver.verified = [1, 4]
        open("third.eth")
        await until("a question") { $0.pendingGate != nil }
        tab.goBack()
        await shows("bzz://site.eth/", 4)
        XCTAssertNil(tab.pendingGate)
        XCTAssertEqual(tab.currentTrust?.level, .verified)
    }

    func testAWebsiteThatLeadsBack() async throws {
        func end() async throws {
            await until("the end") { if case .failed = $0.ensStatus { !$0.webView.isLoading } else { false } }
            let shown = await text()
            XCTAssertTrue(shown?.contains("leads back to the name itself") == true, shown ?? "")
        }
        resolver.websites = [
            "one.tez": "https://one.tez/", "two.tez": "https://three.tez/#part", "three.tez": "https://two.tez/",
            "four.tez": "https://site.eth/",
        ]
        tab.navigate(to: .tez(name: "one.tez", path: "/"))
        try await end()
        XCTAssertEqual(resolver.asked, ["one.tez"])
        tab.navigate(to: .tez(name: "two.tez", path: "/"))
        try await end()
        XCTAssertEqual(resolver.asked, ["one.tez", "two.tez", "three.tez"])
        // It may lead to another name, and be asked for again.
        for count in [4, 6] {
            tab.navigate(to: .tez(name: "four.tez", path: "/"))
            await until("site") { $0.webView.url?.host() == "site.eth" && !$0.webView.isLoading && $0.currentTrust != nil }
            XCTAssertEqual(resolver.asked.count, count + 1)
        }
        // Whoever declines what it leads to can be led there again.
        settings.blockUnverifiedEns = true
        for _ in 1...2 {
            await script("location.href = 'bzz://four.tez/'")
            await until("a question") { $0.pendingGate != nil }
            XCTAssertEqual(tab.addressURL?.host(), "site.eth")
            tab.dismissGate()
        }
    }

    /// Typed in another way than it is written.
    func testANameThatIsWrittenAnotherWay() async throws {
        tab.navigate(to: try XCTUnwrap(BrowserURL.parse("\u{FF33}ite.eth/")))
        await shows("bzz://site.eth/", 1)
        let part = try await part()
        XCTAssertEqual(part, Moving.content(1))
        XCTAssertEqual(tab.currentTrust?.level, .verified)
        XCTAssertEqual(resolver.asked.count, 1)
    }

    /// The address has the key, and not the name that led there.
    func testAKeyThatChanges() async throws {
        final class Keys: NSObject, WKURLSchemeHandler {
            func webView(_: WKWebView, start task: WKURLSchemeTask) {
                let url = task.request.url!
                task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: 2, textEncodingName: nil))
                task.didReceive(Data("ok".utf8))
                task.didFinish()
            }
            func webView(_: WKWebView, stop _: WKURLSchemeTask) {}
        }
        tab.stop()
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(Keys(), forURLScheme: "ipns")
        configuration.setURLSchemeHandler(BzzSchemeHandler(ensResolver: resolver), forURLScheme: "bzz")
        tab = makeTab(configuration, false)
        func isThere(_ address: String, line: UInt = #line) async {
            await until(address, line: line) { $0.webView.url?.absoluteString == address && !$0.webView.isLoading }
        }
        open("docs.example", "/page")
        await isThere("ipns://k51key1/page")
        XCTAssertEqual(tab.currentTrust?.level, .verified)
        open("site.eth")
        await shows("bzz://site.eth/", 2)
        // It has another one by now. The page is what its address says, and
        // that is all.
        tab.goBack()
        await isThere("ipns://k51key1/page")
        await until("asked") { _ in self.resolver.asked.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(tab.currentTrust)
        XCTAssertNil(tab.pendingGate)
        await script("location.href = '/next'")
        await isThere("ipns://k51key1/next")
        XCTAssertNil(tab.currentTrust)
        // The name leads to its new place.
        tab.reload()
        await isThere("ipns://k51key4/next")
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        XCTAssertEqual(resolver.asked, ["docs.example", "site.eth", "docs.example", "docs.example"])
        // The key itself has no name.
        tab.navigate(to: .ipns(URL(string: "ipns://k51key4/next")!))
        await until("asked for by its key") { $0.currentTrust == nil && !$0.webView.isLoading }
        tab.reload()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(resolver.asked.count, 4)
    }

    /// The same page under other addresses.
    func testAPageThatChangesItsAddress() async throws {
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        await script("history.pushState(1, '', '/pushed'); location.hash = 'next'")
        await shows("bzz://site.eth/pushed#next", 1)
        for address in ["bzz://site.eth/pushed", "bzz://site.eth/"] {
            tab.goBack()
            await shows(address, 1)
            XCTAssertEqual(tab.currentTrust?.level, .verified)
        }
        XCTAssertEqual(resolver.asked, ["site.eth"])
        // Coming back to one of them from elsewhere, it is known too.
        tab.goForward()
        await shows("bzz://site.eth/pushed", 1)
        open("other.eth")
        await shows("bzz://other.eth/", 2)
        tab.goBack()
        await shows("bzz://site.eth/pushed", 3)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
    }

    /// It shares its opener's handlers, but not its answer.
    func testAPopUp() async throws {
        tab.stop()
        tab = makeTab(nil, true)
        let opener = tab!
        var popUp: BrowserTab?
        opener.onCreatePopup = { [makeTab] in
            popUp = makeTab!($0, true)
            return popUp?.webView
        }
        open("site.eth")
        await shows("bzz://site.eth/", 1)
        await script("window.open('bzz://site.eth/child', '_blank'); true")
        await until("a pop-up") { _ in popUp != nil }
        tab = try XCTUnwrap(popUp)
        await shows("bzz://site.eth/child", 2)
        XCTAssertEqual(tab.currentTrust?.level, .unverified)
        let part = try await part(of: opener)
        XCTAssertEqual(part, Moving.content(1))
        XCTAssertEqual(resolver.asked.count, 2)
        opener.onCreatePopup = nil
        opener.stop()
    }
}
