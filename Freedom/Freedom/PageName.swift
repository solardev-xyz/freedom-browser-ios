import WebKit

/// The names a tab's pages were opened by, and the one answer each page
/// rests on. What a page is made of and what the shield says about it then
/// belong together, even if the name leads elsewhere a second later.
///
/// The tab looks a name up. The scheme handlers, which WebKit asks for a page
/// and for all it loads under its own name, take the answer from here. While
/// a page is on its way, the one that is shown goes on loading from its own.
@MainActor
final class PageName {
    /// A name looked up for a page. The pages it leads to under the same
    /// name share it.
    @MainActor
    final class Visit {
        let name: String
        /// What the lookup said. Nil while it runs.
        private(set) var outcome: Result<NameResolution, Error>?
        /// What the shield says about the page. Nil until it is sure that the
        /// page is what the name leads to, and may be shown.
        var verdict: ENSTrust?
        /// The user wants the page, although its answer isn't verified.
        var isWanted = false
        /// The page came back as something else, and was asked for again.
        var isLoadedAgain = false
        private let answer: Task<NameResolution, Error>

        fileprivate init(_ name: String, _ answer: Task<NameResolution, Error>) {
            self.name = name.lowercased()
            self.answer = answer
        }

        // WebKit's callbacks let go of it, where an isolated deinit can crash.
        nonisolated deinit {}

        @discardableResult
        func result() async -> Result<NameResolution, Error> {
            let result = await answer.result
            outcome = result
            return result
        }

        /// For the navigation that began it, and ends it.
        func resolution() async throws -> NameResolution {
            try await withTaskCancellationHandler { await result() } onCancel: { [answer] in answer.cancel() }.get()
        }

        fileprivate func site() async throws -> ENSResolvedContent {
            switch try await result().get() {
            case .content(let content): return content
            case .web(let url, _): throw TezosDomainsError.notContent(url)
            }
        }

        var content: ENSResolvedContent? {
            if case .success(.content(let content))? = outcome { content } else { nil }
        }

        /// Whether `url` is under the page's own name.
        func covers(_ url: URL?) -> Bool {
            guard let url else { return false }
            // Until it is known where it leads.
            guard outcome != nil else { return url.nameHost == name }
            guard let page = content?.uri else { return false }
            return url.scheme?.lowercased() == page.scheme?.lowercased() && url.nameHost == page.nameHost
        }

        /// A DNS name's IPNS key takes its place in the address, which then
        /// says itself what the page is made of.
        fileprivate var isKey: Bool { content.map { $0.uri.nameHost != name } ?? false }
    }

    private struct Page {
        var visit: Visit?
        /// What it is made of, where that is known.
        var made: ENSResolvedContent?
        var navigation: WKNavigation?

        init(_ visit: Visit? = nil) {
            self.visit = visit
            if let visit, visit.isKey { made = visit.content }
        }
    }

    private let resolver: any ENSResolving
    private var shown = Page()
    /// The page that takes its place, once WebKit has its first bytes.
    private var coming: Page?

    init(resolver: any ENSResolving) {
        self.resolver = resolver
    }

    func lookUp(_ name: String) -> Visit {
        Visit(name, Task { [resolver] in try await resolver.resolveName(name) })
    }

    // MARK: - From page to page

    /// The tab loads what `visit` leads to.
    func bring(_ visit: Visit) { coming = Page(visit) }

    /// WebKit is about to load `url`: the tab wants it, or a page does.
    func goes(to url: URL) {
        guard coming?.visit?.covers(url) != true else { return }
        coming = Page(shown.visit?.covers(url) == true ? shown.visit : nil)
    }

    /// WebKit is about to load a page that stands for itself.
    func goesElsewhere() { coming = Page() }

    /// WebKit goes back or forward to its current item, a page `visit` is
    /// about.
    func goesBack(to visit: Visit, in webView: WKWebView) {
        coming = Page(visit)
        coming?.made = webView.backForwardList.currentItem.flatMap(history.object(forKey:))?.made
    }

    func starts(_ navigation: WKNavigation?) { coming?.navigation = navigation }

    /// `navigation` came to nothing. False if it isn't the latest.
    func stays(after navigation: WKNavigation?) -> Bool {
        guard let coming, coming.navigation === navigation else { return false }
        self.coming = nil
        return true
    }

    /// The page is there.
    func arrives(in webView: WKWebView) {
        shown = coming ?? Page()
        coming = nil
        guard let item = webView.backForwardList.currentItem else { return }
        history.setObject(Record(shown), forKey: item)
    }

    /// The page that is shown has another address now.
    func moves(in webView: WKWebView) {
        guard coming == nil, let item = webView.backForwardList.currentItem,
              history.object(forKey: item) == nil, shown.visit?.covers(item.url) == true else { return }
        history.setObject(Record(shown), forKey: item)
    }

    // MARK: - What the tab wants to know

    /// What the shield says: about the page on its way, if there is one.
    var verdict: ENSTrust? { (coming ?? shown).visit?.verdict }

    /// The visit the page that is shown belongs to.
    var visit: Visit? { shown.visit }

    /// Whether another page is on its way.
    var isLeaving: Bool { coming != nil }

    /// Whether there is an answer for a page at `url` that WebKit is about to
    /// load.
    func covers(_ url: URL) -> Bool { coming?.visit?.covers(url) == true || shown.visit?.covers(url) == true }

    /// Whether the page that is shown is what its name leads to.
    var isCurrent: Bool {
        guard let made = shown.made, let content = shown.visit?.content else { return false }
        return made.isSame(as: content)
    }

    /// The name that led to `url` where the address doesn't have it.
    func name(behind url: URL) -> String? {
        guard let visit = shown.visit, visit.isKey, visit.covers(url) else { return nil }
        return visit.name
    }

    /// The same for the page WebKit is about to go back or forward to.
    func name(returningTo url: URL, in webView: WKWebView) -> String? {
        guard let item = webView.backForwardList.currentItem, item.url == url else { return nil }
        return history.object(forKey: item)?.name
    }

    // MARK: - For the scheme handlers

    /// A pop-up shares its opener's handlers, so they have to find the page
    /// by the view that asks.
    private static let tabs = NSMapTable<WKWebView, PageName>.weakToWeakObjects()

    func show(in webView: WKWebView) { Self.tabs.setObject(self, forKey: webView) }

    /// What `name` leads to, for something the page in `webView` loads, or
    /// for the page itself.
    static func content(
        of name: String, for request: URLRequest, in webView: WKWebView, else resolver: any ENSResolving
    ) async throws -> ENSResolvedContent {
        let tab = tabs.object(forKey: webView)
        if request.url == request.mainDocumentURL, let visit = tab?.coming?.visit, visit.name == name {
            let content = try await visit.site()
            if tab?.coming?.visit === visit { tab?.coming?.made = content }
            return content
        }
        guard let page = tab?.shown, let visit = page.visit, visit.name == name else {
            return try await resolver.resolveContent(name)
        }
        if let made = page.made { return made }
        return try await visit.site()
    }

    // MARK: - Pages that come back

    /// Back and Forward can show a page as it was left, without asking for
    /// it again. So the tab keeps what each page in its history is made of,
    /// and the name that led there.
    private final class Record {
        let name: String?
        let made: ENSResolvedContent?

        init(_ page: Page) { (name, made) = (page.visit?.name, page.made) }

        nonisolated deinit {}
    }

    private let history = NSMapTable<WKBackForwardListItem, Record>.weakToStrongObjects()
}

private extension ENSResolvedContent {
    /// The same site, whoever vouches for it.
    func isSame(as other: Self) -> Bool {
        (uri, contentRef, codec, basePath) == (other.uri, other.contentRef, other.codec, other.basePath)
    }
}
