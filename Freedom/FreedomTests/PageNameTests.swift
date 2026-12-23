@testable import Freedom
import IPFSKit
import RadicleKit
import WebKit
import XCTest

/// Every name leads elsewhere each time it is looked up. The first answer
/// is verified, the others aren't.
@MainActor
private final class Moving: ENSResolving {
    var asked: [String] = []
    var codecs: [ENSContentCodec] = []
    var whileAsked: (() async -> Void)?
    /// From now on it is the same answer.
    var isResting = false
    private var count = 0

    static func content(_ count: Int) -> String { String(repeating: "0", count: 63) + "\(count)" }

    func resolveContent(_ name: String) async throws -> ENSResolvedContent {
        asked.append(name)
        if !isResting { count += 1 }
        let count = count
        await whileAsked?()
        var page = URLComponents()
        (page.scheme, page.host) = ("bzz", name.lowercased())
        return ENSResolvedContent(
            name: name.lowercased(), uri: page.url!, contentRef: Self.content(count),
            codec: codecs.isEmpty ? .bzz : codecs.removeFirst(),
            trust: ENSTrust(
                level: count == 1 ? .verified : .unverified, method: .quorum, block: nil,
                agreed: [], dissented: [], queried: [], k: 3, m: 2
            )
        )
    }
}

/// A page, what it loads and its shield rest on one answer.
@MainActor
final class PageNameTests: XCTestCase {
    private let resolver = Moving()
    private lazy var page = PageName(resolver: resolver)

    private func served(_ name: String, in view: WKWebView) async throws -> ENSResolvedContent {
        try await PageName.content(of: name, for: URLRequest(url: URL(string: "bzz://\(name)/")!), in: view, else: resolver)
    }

    private func open(_ name: String) async throws -> ENSResolvedContent {
        guard case .content(let content) = try await page.open(name) else { throw CancellationError() }
        return content
    }

    func testThePageIsWhatItsShieldIsAbout() async throws {
        let view = WKWebView()
        page.show(in: view)
        let shield = try await open("Site.eth")
        for _ in 0..<2 {
            let part = try await served("site.eth", in: view)
            XCTAssertEqual([part.contentRef, "\(part.trust.level)"], [shield.contentRef, "verified"])
        }
        XCTAssertEqual(resolver.asked, ["Site.eth"])

        // Another name the page loads from, and another tab with the same one.
        let other = try await served("other.eth", in: view)
        XCTAssertEqual(other.contentRef, Moving.content(2))
        let elsewhere = try await served("site.eth", in: WKWebView())
        XCTAssertEqual(elsewhere.contentRef, Moving.content(3))

        // The next visit is told what is so then.
        let next = try await open("site.eth")
        XCTAssertEqual([next.contentRef, "\(next.trust.level)"], [Moving.content(4), "unverified"])
        let part = try await served("site.eth", in: view)
        XCTAssertEqual(part.contentRef, Moving.content(4))
        page.leave()
        let after = try await served("site.eth", in: view)
        XCTAssertEqual(after.contentRef, Moving.content(5))
    }

    /// Back and Forward: WebKit asks for the page while its name is still
    /// being looked up.
    func testAPageAskedForEarlyWaits() async throws {
        let view = WKWebView()
        page.show(in: view)
        var goOn: CheckedContinuation<Void, Never>?
        resolver.whileAsked = { await withCheckedContinuation { goOn = $0 } }
        let shield = Task { try await open("site.eth") }
        while goOn == nil { await Task.yield() }
        let part = Task { try await served("site.eth", in: view) }
        try await Task.sleep(for: .milliseconds(50))
        goOn?.resume()
        let refs = try await [shield.value.contentRef, part.value.contentRef]
        XCTAssertEqual(refs, [Moving.content(1), Moving.content(1)])
    }

    func testWhichAddressesArePartOfIt() async throws {
        XCTAssertFalse(page.contains(URL(string: "bzz://site.eth/")))
        _ = try await open("site.eth")
        XCTAssertTrue(page.contains(URL(string: "bzz://site.eth/a?b#c")))
        XCTAssertTrue(page.contains(URL(string: "BZZ://Site.ETH")))
        for other in ["ipfs://site.eth/", "bzz://other.eth/", "bzz://a.site.eth/", "https://site.eth/", "about:blank"] {
            XCTAssertFalse(page.contains(URL(string: other)), other)
        }
        XCTAssertFalse(page.contains(nil))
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
        let content = try await open("🦊.eth")
        view.load(URLRequest(url: content.uri))
        await fulfillment(of: [loaded.done], timeout: 20)
        XCTAssertEqual(resolver.asked, ["🦊.eth"], "the answer the tab has")
        let text = try await view.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(text?.contains("ipfs") == true, text ?? "")
        XCTAssertTrue(page.contains(view.url), view.url?.absoluteString ?? "nowhere")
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
@MainActor
final class NamedPageTabTests: XCTestCase {
    /// Stands in for the node's gateway. A page says which content it is.
    private final class Gateway: URLProtocol, @unchecked Sendable {
        override static func canInit(with request: URLRequest) -> Bool { request.url?.port == BzzSchemeHandler.beeAPIPort }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let content = request.url!.pathComponents.dropFirst(2).first ?? ""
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
    private var keep: [Any] = []

    override func setUp() async throws {
        URLProtocol.registerClass(Gateway.self)
        let stack = try ChainStackBundle()
        stack.settings.blockUnverifiedEns = false
        let swarm = try await SwarmBridgeTestFixture()
        let wallet = try makeWalletServices(vault: swarm.vault, bundle: stack)
        let radicle = RadicleNode()
        let permissions = try inMemoryContainer(for: RadiclePermission.self)
        tab = BrowserTab(
            ensResolver: resolver, settings: stack.settings, wallet: wallet.services, swarm: swarm.services,
            radicle: RadicleServices(
                node: radicle, permissionStore: RadiclePermissionStore(context: permissions.mainContext),
                seedTracker: RadicleSeedTracker(node: radicle), nodeFailureReason: { nil }
            ),
            adblock: AdblockService(settings: stack.settings), ipfs: IPFSNode()
        )
        keep = [stack, swarm, wallet, permissions]
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(Gateway.self)
        tab.stop()
        tab = nil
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
        let giveUp = ContinuousClock.now + .seconds(10)
        while tab.webView.url?.scheme != "about", ContinuousClock.now < giveUp { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(tab.currentTrust)
    }
}
