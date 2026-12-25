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
        /// As it was asked for, which isn't always how it is written: the
        /// answer has that.
        let name: String
        /// What the lookup said. Nil while it runs.
        private(set) var outcome: Result<NameResolution, Error>?
        /// What the shield says about the page. Nil until it is there, is
        /// what the name leads to, and may be shown.
        var verdict: ENSTrust?
        /// The page may be shown, even if its answer isn't verified.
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
            return content?.covers(url) ?? false
        }

        /// Whether it is about `name`, however that was typed.
        func isAbout(_ name: String?) -> Bool {
            guard let content else { return name == self.name }
            return name == content.name || name == content.uri.nameHost
        }
    }

    private struct Page {
        var visit: Visit?
        /// What it is made of, where that is known.
        var made: ENSResolvedContent?
        /// Where the tab sends WebKit without a name.
        var address: URL?
        /// What the tab has asked WebKit for.
        var asked: URL?
        /// The tab has asked WebKit for it, and WebKit hasn't come to it yet.
        var isAhead = false
        var navigation: WKNavigation?
        /// Its place in the history, and the one Back or Forward left for it.
        var item, left: WKBackForwardListItem?

        /// The page's own answer, where its address is an IPNS key. That says
        /// itself what the page is made of, but not which name led there.
        var key: ENSResolvedContent? { made.flatMap { $0.isKey ? $0 : nil } }

        func leads(to url: URL) -> Bool {
            address?.isBeside(url) == true || visit?.covers(url) == true || key?.covers(url) == true
        }
    }

    private let resolver: any ENSResolving
    private var shown = Page()
    /// The page that takes its place, once WebKit has its first bytes.
    private var coming: Page?
    /// What the tab asked WebKit for before that, and WebKit hasn't come to
    /// either. It is still going to say so.
    private var overtaken: [URL] = []

    init(resolver: any ENSResolving) {
        self.resolver = resolver
    }

    // As for a visit.
    nonisolated deinit {}

    func lookUp(_ name: String) -> Visit {
        Visit(name, Task { [resolver] in try await resolver.resolveName(name) })
    }

    // MARK: - From page to page

    /// The tab loads `url`, which `visit` leads to, or no name does.
    func bring(_ url: URL, _ visit: Visit? = nil) {
        if let coming, coming.isAhead, let asked = coming.asked { overtaken.append(asked) } else { overtaken = [] }
        coming = Page(
            visit: visit, made: visit?.content.flatMap { $0.isKey ? $0 : nil }, address: visit == nil ? url : nil,
            asked: url, isAhead: true
        )
    }

    /// Whether the tab has asked for another page since WebKit began with
    /// `url`. WebKit says so all the same, and then lets go of it.
    func isPast(_ url: URL, goesBack: Bool) -> Bool {
        guard let coming, coming.isAhead else { return false }
        if goesBack || coming.visit != nil && !coming.leads(to: url) { return true }
        // The same site, but another page of it.
        return coming.asked?.isWritten(like: url) != true && overtaken.contains { $0.isWritten(like: url) }
    }

    /// Whether the tab itself has asked for `url` just now.
    func isAhead(_ url: URL) -> Bool { coming?.isAhead == true && coming?.leads(to: url) == true }

    /// WebKit is about to load `url`: the tab wants it, or a page does.
    func goes(to url: URL) {
        if coming?.leads(to: url) == true {
            coming?.isAhead = false
        } else {
            coming = shown.leads(to: url) ? Page(visit: shown.visit, made: shown.key, address: shown.address) : Page()
        }
    }

    /// WebKit won't load `url`, but look for its place in the page that is
    /// shown. If the tab looked its name up for that, returns the visit:
    /// whether the page still is what it leads to is for the tab to see.
    func stays(for url: URL) -> Visit? {
        guard isAhead(url), let page = coming else { return nil }
        coming = nil
        guard let visit = page.visit else { return nil }
        shown.visit = visit
        return visit
    }

    /// WebKit is about to load a page that stands for itself.
    func goesElsewhere() { coming = Page() }

    /// WebKit goes back or forward to its current item, a page `visit` is
    /// about.
    func goesBack(to visit: Visit, in webView: WKWebView) {
        let item = webView.backForwardList.currentItem
        coming = Page(visit: visit, made: item.flatMap(history.object(forKey:))?.made)
        // Whoever refuses this one too doesn't want the one before again.
        if shown.item !== refused { coming?.left = shown.item }
        refused = nil
    }

    func starts(_ navigation: WKNavigation?, in webView: WKWebView) {
        // It was taken for a place in the page that is shown.
        if coming == nil, let url = webView.url { goes(to: url) }
        coming?.navigation = navigation
    }

    /// `navigation` came to nothing. False if it isn't the latest.
    func stays(after navigation: WKNavigation?, in webView: WKWebView) -> Bool {
        guard let coming, coming.navigation === navigation else { return false }
        self.coming = nil
        moves(in: webView)
        return true
    }

    /// The tab wants no other page. One that has begun to load says itself
    /// when it is over.
    func stops() {
        if coming?.navigation == nil { coming = nil }
    }

    /// The page is there.
    func arrives(in webView: WKWebView) {
        shown = coming ?? Page()
        coming = nil
        shown.item = webView.backForwardList.currentItem
        guard let item = shown.item else { return }
        history.setObject(Record(shown), forKey: item)
    }

    /// The page that is shown has another address now.
    func moves(in webView: WKWebView) {
        guard coming == nil, let item = webView.backForwardList.currentItem else { return }
        shown.item = item
        guard history.object(forKey: item) == nil, shown.leads(to: item.url) else { return }
        history.setObject(Record(shown), forKey: item)
    }

    /// The user doesn't want the page that came back. Returns the one they
    /// left for it, and the name that led there. A page can push its own
    /// addresses over it: then `isGone`.
    func refuses(in webView: WKWebView) -> (left: WKBackForwardListItem, name: String?, isGone: Bool)? {
        guard let left = shown.left else { return nil }
        let list = webView.backForwardList
        let isGone = !(list.backList + list.forwardList).contains(left)
        // Asked about this one again, they aren't sent there a second time.
        if isGone { shown.left = nil }
        refused = shown.item
        return (left, history.object(forKey: left)?.name, isGone)
    }

    private var refused: WKBackForwardListItem?

    // MARK: - What the tab wants to know

    /// What the shield says about the page that is shown. Nothing while
    /// another one is on its way, whose address the tab already has.
    var verdict: ENSTrust? {
        guard coming == nil || coming?.visit === shown.visit else { return nil }
        return shown.visit?.verdict
    }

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

    /// The name that led to `url` where the address doesn't have it, wherever
    /// that leads by now.
    func name(behind url: URL) -> String? {
        guard let key = shown.key, key.covers(url) else { return nil }
        return key.name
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
        if request.url == request.mainDocumentURL, let visit = tab?.coming?.visit, visit.isAbout(name) {
            let content = try await visit.site()
            if tab?.coming?.visit === visit { tab?.coming?.made = content }
            return content
        }
        if let made = tab?.shown.made, made.name == name || made.uri.nameHost == name { return made }
        if let visit = tab?.shown.visit, visit.isAbout(name) { return try await visit.site() }
        return try await resolver.resolveContent(name)
    }

    // MARK: - Pages that come back

    /// Back and Forward can show a page as it was left, without asking for
    /// it again. So the tab keeps what each page in its history is made of,
    /// and the name that led there.
    private final class Record {
        let name: String?
        let made: ENSResolvedContent?

        init(_ page: Page) {
            made = page.made
            name = made?.name ?? page.visit?.content?.name ?? page.visit?.name
        }

        nonisolated deinit {}
    }

    private let history = NSMapTable<WKBackForwardListItem, Record>.weakToStrongObjects()
}

extension URL {
    /// The same address, though WebKit may write it another way.
    func isWritten(like other: URL) -> Bool {
        func parts(_ url: URL) -> [String?] {
            let parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
            return [
                parts?.scheme?.lowercased(), parts?.percentEncodedHost?.lowercased(), parts?.port.map(String.init),
                Self.withoutDots(parts?.percentEncodedPath ?? ""), parts?.percentEncodedQuery, parts?.percentEncodedFragment,
            ]
        }
        return parts(self) == parts(other)
    }

    /// The path as WebKit has it: `/a/../b`, also with `%2e` for a dot, is `/b`.
    private static func withoutDots(_ path: String) -> String {
        var kept: [Substring] = []
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        for (index, segment) in zip(segments.indices, segments) {
            let dots = segment.lowercased().replacingOccurrences(of: "%2e", with: ".")
            guard dots == "." || dots == ".." else { kept.append(segment); continue }
            if dots == ".." { _ = kept.popLast() }
            if index == segments.indices.last { kept.append("") }
        }
        return "/" + kept.joined(separator: "/")
    }
}

private extension URL {
    /// Under the same name, or key.
    func isBeside(_ other: URL) -> Bool {
        scheme?.lowercased() == other.scheme?.lowercased() && nameHost == other.nameHost
    }
}

private extension ENSResolvedContent {
    /// A DNS name is loaded by its content's key, which then stands in the
    /// address.
    var isKey: Bool { codec == .ipns && uri.ensName == nil }

    func covers(_ url: URL) -> Bool { uri.isBeside(url) }

    /// The same site, whoever vouches for it.
    func isSame(as other: Self) -> Bool {
        (uri, contentRef, codec, basePath) == (other.uri, other.contentRef, other.codec, other.basePath)
    }
}
