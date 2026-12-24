@testable import Freedom
import Foundation
import WebKit
import XCTest

/// A web view with a tab's bridge, for pages that are served from this Mac.
@MainActor
final class WebTab: NSObject, WKNavigationDelegate {
    struct PageError: Equatable {
        let code: Int?
        let message: String
        var reason: String?
    }

    let view: WKWebView
    let bridge: PageBridge
    /// The user, who is shown a question.
    var asked: (CorePrompt) -> Void = { XCTFail("nothing to ask: \($0.kind)") }
    private var loaded: CheckedContinuation<Void, Error>?
    private weak var shown: CorePrompt?

    init(_ phone: ScriptedPhone) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        PageBridge.scripts().forEach(configuration.userContentController.addUserScript)
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: configuration)
        bridge = PageBridge(view, pages: phone.pages, swarm: phone.swarm, radicle: phone.radicle)
        super.init()
        view.navigationDelegate = self
        watch()
    }

    nonisolated deinit {}

    private func watch() {
        withObservationTracking { _ = bridge.prompt } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watch()
                guard let prompt = self.bridge.prompt, prompt !== self.shown else { return }
                self.shown = prompt
                self.asked(prompt)
            }
        }
    }

    func load(_ address: URL) async throws {
        try await withCheckedThrowingContinuation { (loaded: CheckedContinuation<Void, Error>) in
            self.loaded = loaded
            view.load(URLRequest(url: address))
        }
    }

    func goBack() async throws {
        try await withCheckedThrowingContinuation { (loaded: CheckedContinuation<Void, Error>) in
            self.loaded = loaded
            view.goBack()
        }
    }

    func webView(_ view: WKWebView, didCommit _: WKNavigation!) { bridge.committed(view.url) }

    func webView(_: WKWebView, didFinish _: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    /// What this script of the page's returns, in the end.
    @discardableResult
    func run(_ script: String) async throws -> JSONValue {
        let value = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        return value.flatMap { JSONValue($0) } ?? .null
    }

    /// How an expression of the page's fails.
    func error(of expression: String, line: UInt = #line) async throws -> PageError? {
        let error = try await run("""
        try { await \(expression); return null }
        catch (e) { return { code: e.code, message: e.message, reason: e.data && e.data.reason } }
        """)
        guard let message = error["message"]?.string else { XCTFail("it worked", line: line); return nil }
        var code: Int?
        if case .number(let number)? = error["code"] { code = Int(number) }
        return PageError(code: code, message: message, reason: error["reason"]?.string)
    }
}
