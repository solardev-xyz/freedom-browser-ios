import CoreKit
import Foundation
import Observation
import OSLog
import UIKit
import WebKit

private let log = Logger(subsystem: "com.browser.Freedom", category: "PageBridge")

/// A tab's page to the engine's providers: which document asks through
/// `window.ethereum`, `window.swarm` or `window.radicle`, and the way back to
/// it.
///
/// A page says nothing about itself that is believed. WebKit gives every
/// frame the way to the app, so an iframe is turned away here: it must not
/// act as the page it is in. And `WKWebView.url` names a page while the one
/// before it still runs, so what counts is the address of the last document
/// that WebKit has committed.
@Observable
final class PageBridge: NSObject, WKScriptMessageHandler, PageHost {
    private enum Provider: String, CaseIterable {
        case ethereum = "freedomEthereum"
        case swarm = "freedomSwarm"
        case radicle = "freedomRadicle"
    }

    private(set) var document: PageDocument?
    private(set) var address: URL?
    var prompt: CorePrompt?

    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private let pages: CorePages
    @ObservationIgnored private let swarm: SwarmPages
    @ObservationIgnored private let radicle: RadiclePages

    /// Requests go on in the order the page made them: of two updates of a
    /// feed the later one counts.
    @ObservationIgnored private var lastRead: Task<Void, Never>?

    /// Of all tabs' documents.
    private static var lastNavigation = 0

    init(_ webView: WKWebView, pages: CorePages, swarm: SwarmPages, radicle: RadiclePages) {
        (self.webView, self.pages, self.swarm, self.radicle) = (webView, pages, swarm, radicle)
        super.init()
        // It holds on to this, which is why this doesn't hold on to the tab.
        for provider in Provider.allCases {
            webView.configuration.userContentController.add(self, name: provider.rawValue)
        }
    }

    nonisolated deinit {}

    // MARK: - The page's own side

    /// For every document anew: a wallet has another ID in each (EIP-6963).
    static func scripts() -> [WKUserScript] {
        let info = Info(uuid: UUID().uuidString.lowercased())
        guard let json = try? JSONEncoder().encode(info) else { return [] }
        return ["\(ethereum)(\(String(decoding: json, as: UTF8.self)));", swarm, radicle].map {
            WKUserScript(source: $0, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        }
    }

    private struct Info: Encodable {
        let uuid: String
        let name = "Freedom Browser"
        let icon = PageBridge.icon
        let rdns = "baby.freedom.browser"
    }

    private static let ethereum = script("EthereumPage")
    private static let swarm = script("SwarmPage")
    private static let radicle = script("RadiclePage")
    private static let icon = "data:image/png;base64,"
        + (UIImage(named: "WalletProviderIcon")?.pngData()?.base64EncodedString() ?? "")

    private static func script(_ name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            assertionFailure("\(name).js isn't in the app")
            return ""
        }
        return source.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Which document it is

    /// The main frame has a new document. It hears of what happens to its
    /// site from now on, whether it asks for anything or not.
    func committed(_ url: URL?) {
        left()
        Self.lastNavigation += 1
        (document, address) = (PageDocument(navigation: Self.lastNavigation, at: url), url)
        pages.see(self)
    }

    /// The document is gone, and what it asked for with it: another one has
    /// taken its place, the tab is closed, or its process has ended.
    func left() {
        guard let document else { return }
        self.document = nil
        prompt?.decide(.closed(.navigated))
        swarm.left(document.navigation)
    }

    /// Whether a frame's security origin is the origin of `pageURL`.
    /// WebKit reports a default port as 0 and lower-cases special-scheme
    /// hosts; an opaque origin (empty protocol) never matches.
    static func isSameOrigin(senderProtocol: String, senderHost: String, senderPort: Int, pageURL: URL?) -> Bool {
        guard !senderProtocol.isEmpty, let pageURL, let scheme = pageURL.scheme?.lowercased(),
              let host = pageURL.host(percentEncoded: true) else { return false }
        func port(_ port: Int?) -> Int {
            switch (scheme, port) {
            case (_, nil), ("http", 80), ("ws", 80), ("https", 443), ("wss", 443): 0
            case (_, let port?): port
            }
        }
        return scheme == senderProtocol.lowercased() && host.lowercased() == senderHost.lowercased()
            && port(pageURL.port) == port(senderPort)
    }

    // MARK: - What it asks for

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        let sender = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, let provider = Provider(rawValue: message.name), let document,
              let body = message.body as? [String: Any], let id = body["id"] as? Int, (1..<(1 << 53)).contains(id),
              let method = body["method"] as? String, let params = body["params"] as? String else {
            return log.notice("dropped a message from \(sender.protocol, privacy: .public)://\(sender.host, privacy: .private)")
        }
        // A document that WebKit keeps apart from its own address, as in a
        // sandbox, is nobody's.
        guard Self.isSameOrigin(
            senderProtocol: sender.protocol, senderHost: sender.host, senderPort: sender.port, pageURL: address
        ) else {
            return answer(provider, id, PageRefusal.noAddress)
        }
        switch provider {
        case .ethereum, .radicle:
            guard Self.mayUseWallet(document.site) else {
                let what = provider == .ethereum ? "a wallet" : "Radicle"
                return answer(provider, id, PageRefusal(4100, "A page has to be encrypted (https) to use \(what)"))
            }
            guard let params = JSONValue(ofPage: params) else { return answer(provider, id, PageRefusal.invalid) }
            Task {
                let answer = provider == .ethereum
                    ? await pages.request(method, params, from: self) : await radicle.request(method, params, from: self)
                guard self.document == document else { return }
                switch answer {
                case .result(let result): self.answer(provider, id, ["result": result])
                case .error(let refusal): self.answer(provider, id, refusal)
                }
            }
        case .swarm:
            let before = lastRead
            lastRead = Task {
                async let read = Self.read(params)
                await before?.value
                let params = await read
                guard self.document == document else { return }
                guard let params else { return self.answer(provider, id, PageRefusal.invalid) }
                swarm.request(method, params, from: self) { [weak self] part, from, count in
                    guard let self else { throw CancellationError() }
                    return try await bytes(of: id, part, from, count, in: document)
                } answer: { [weak self] answer in
                    guard let self, self.document == document else { return }
                    switch answer {
                    case .result(let json): call(provider, "answer", id, #"{"result":\#(String(decoding: json, as: UTF8.self))}"#)
                    case .error(let refusal): self.answer(provider, id, refusal)
                    }
                }
            }
        }
    }

    /// What a page's `window.swarm` sends. Its script keeps to this limit; a
    /// page that goes around it is turned away.
    @concurrent
    nonisolated private static func read(_ params: String) async -> TypedValue? {
        guard params.utf8.count <= 900 << 10 else { return nil }
        return JSONValue(ofPage: params).map(TypedValue.init(json:))
    }

    /// Some of the bytes that `document` keeps for its request `id`. It has
    /// them until it has its answer.
    private func bytes(of id: Int, _ part: Int, _ from: Int, _ count: Int, in document: PageDocument) async throws -> Data {
        guard self.document == document, let webView else { throw CancellationError() }
        let piece = try await webView.evaluateJavaScript("window.__freedomSwarm.piece(\(id), \(part), \(from), \(count))")
        guard let text = piece as? String, text.utf8.count <= count * 4 / 3 + 4, let bytes = Data(base64Encoded: text) else {
            throw PageRefusal.invalid
        }
        return bytes
    }

    /// Anyone between here and the server could write what is on an
    /// unencrypted page.
    static func mayUseWallet(_ site: SiteIdentity?) -> Bool {
        guard case .page(let origin)? = site, origin.scheme == .http else { return true }
        #if DEBUG
        return !origin.isUnencryptedRemote
        #else
        return false
        #endif
    }

    // MARK: - What it hears

    func hear(_ event: PageEvent) {
        switch event {
        case .accountsChanged(let accounts): tell(.ethereum, "accountsChanged", .array(accounts.map(JSONValue.string)))
        case .chainChanged(let chain): tell(.ethereum, "chainChanged", .string(Self.hex(chain)))
        case .connect(let chain): tell(.ethereum, "connect", ["chainId": .string(Self.hex(chain))])
        case .swarm(let name, let data): tell(.swarm, name, data)
        case .radicle(let name, let data): tell(.radicle, name, data)
        }
    }

    private static func hex(_ chain: Int) -> String { "0x" + String(chain, radix: 16) }

    private func tell(_ provider: Provider, _ event: String, _ data: JSONValue) {
        call(provider, "tell", event, Self.json(data))
    }

    private func answer(_ provider: Provider, _ id: Int, _ refusal: PageRefusal) {
        var error: [String: JSONValue] = ["code": .number(Double(refusal.code)), "message": .string(refusal.message)]
        error["data"] = refusal.data
        answer(provider, id, ["error": .object(error)])
    }

    private func answer(_ provider: Provider, _ id: Int, _ answer: JSONValue) {
        call(provider, "answer", id, Self.json(answer))
    }

    /// Numbers and strings are written the same in JSON and in a script.
    private func call(_ provider: Provider, _ function: String, _ first: some Encodable, _ json: String) {
        let object = "window.__\(provider.rawValue)"
        webView?.evaluateJavaScript("\(object) && \(object).\(function)(\(Self.json(first)), \(Self.json(json)));")
    }

    private static func json(_ value: some Encodable) -> String {
        guard let json = try? JSONEncoder().encode(value) else { return "null" }
        return String(decoding: json, as: UTF8.self)
    }
}
