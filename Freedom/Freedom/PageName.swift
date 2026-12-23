import WebKit

/// The name a tab's page was opened by, and the one answer it rests on. What
/// the page is made of and what the shield says about it then belong
/// together, even if the name leads elsewhere a second later.
///
/// The tab looks the name up, and the scheme handlers, which WebKit asks for
/// the page and everything the page loads under its own name, take the
/// answer from here.
@MainActor
final class PageName {
    private struct Visit {
        let name: String
        let answer: Task<NameResolution, Error>
        /// Once it is known.
        var content: ENSResolvedContent?
        var isLoadedAgain = false
    }

    private let resolver: any ENSResolving
    private var visit: Visit?

    init(resolver: any ENSResolving) {
        self.resolver = resolver
    }

    /// Looks `name` up for a visit that begins.
    func open(_ name: String) async throws -> NameResolution {
        let answer = Task { try await resolver.resolveName(name) }
        visit = Visit(name: name.lowercased(), answer: answer)
        let found = try await withTaskCancellationHandler { try await answer.value } onCancel: { answer.cancel() }
        if case .content(let content) = found, visit?.answer == answer { visit?.content = content }
        return found
    }

    /// The visit is over.
    func leave() { visit = nil }

    /// Whether `url` is part of the page that was opened: what the shield
    /// says is about that one only.
    func contains(_ url: URL?) -> Bool {
        guard let url, let page = visit?.content?.uri else { return false }
        return url.scheme?.lowercased() == page.scheme
            && url.host(percentEncoded: false)?.lowercased() == page.host(percentEncoded: false)?.lowercased()
    }

    // MARK: - For the scheme handlers

    /// A pop-up shares its opener's handlers, so they have to find the page
    /// by the view that asks.
    private static let shown = NSMapTable<WKWebView, PageName>.weakToWeakObjects()

    func show(in webView: WKWebView) { Self.shown.setObject(self, forKey: webView) }

    /// What `name` leads to, for a request of the page in `webView`, or for
    /// the page itself.
    static func content(
        of name: String, for request: URLRequest, in webView: WKWebView, else resolver: any ENSResolving
    ) async throws -> ENSResolvedContent {
        guard let page = shown.object(forKey: webView), let visit = page.visit,
              name == visit.content?.name ?? visit.name else {
            return try await resolver.resolveContent(name)
        }
        switch try await visit.answer.value {
        case .content(let content):
            if request.url == request.mainDocumentURL { page.served = content.contentRef }
            return content
        case .web(let url, _): throw TezosDomainsError.notContent(url)
        }
    }

    // MARK: - Pages that come back

    /// Back and Forward can show a page as it was left, without asking for
    /// it again. So the tab keeps what each page in its history is made of.
    private let history = NSMapTable<WKBackForwardListItem, NSString>.weakToStrongObjects()
    /// The page last asked for, until it is shown.
    private var served: String?

    /// Another page is on its way. What was asked for before isn't it.
    func expectPage() { served = nil }

    /// `webView` shows another page, or the same one under another address.
    func note(_ webView: WKWebView, isNewPage: Bool) {
        guard let item = webView.backForwardList.currentItem else { return }
        if isNewPage, let content = served {
            history.setObject(content as NSString, forKey: item)
            served = nil
        } else if history.object(forKey: item) == nil, contains(item.url), let content = visit?.content {
            history.setObject(content.contentRef as NSString, forKey: item)
        }
    }

    /// Whether the page that is shown came from another answer than the
    /// visit's, and has to be loaded again. True once in a visit at most.
    func mustLoadAgain(in webView: WKWebView) -> Bool {
        guard let visit, !visit.isLoadedAgain, let content = visit.content,
              let item = webView.backForwardList.currentItem, contains(item.url),
              history.object(forKey: item) as String? != content.contentRef else { return false }
        self.visit?.isLoadedAgain = true
        return true
    }
}
