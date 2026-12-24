import Foundation
import OSLog
import WebKit

private let log = Logger(subsystem: "com.browser.Freedom", category: "BridgeGate")

/// Decides which page messages the tab's provider bridges (`window.ethereum`,
/// `window.swarm`, `window.radicle`) act on, and which document a reply may
/// still reach. One per `BrowserTab`, shared by its three bridges.
///
/// Every bridge acts under the origin of the tab's current page (its
/// grants, its publisher identity, its wallet connection). That is only
/// right when the message really came from that page:
///
/// - **Sub-frames.** WebKit exposes `window.webkit.messageHandlers` in every
///   frame, so an embedded iframe can post a request whether or not the
///   preload runs there. SWIP §"Iframe and Nested Context Behavior": an
///   iframe MUST NOT inherit the parent frame's permissions. Desktop accepts
///   only main-frame messages too (security audit O-6, freedom-browser#433).
/// - **The page that is leaving.** While a navigation is provisional,
///   `WKWebView.url` (and so `displayURL`) already names the destination
///   (WebKit's `PageLoadState::activeURL`), yet the old document keeps
///   running until the commit. Its requests would be handled under the
///   destination's origin. So the sender's security origin has to match
///   the URL the tab is acting for; while an ENS name or onchain app is
///   still resolving, nothing matches.
/// - **Late replies.** A reply that arrives after the main frame committed
///   a new document would resolve the new page's request with the same id
///   (ids restart per document) and hand it the old page's data. SWIP
///   §"Timeouts": a provider MUST NOT deliver a response to a different
///   document. Each admitted request id carries the document generation
///   it arrived in, and the reply channel drops it once that changed.
@MainActor
final class BridgePageGate {
    /// The URL whose origin the bridges currently act for, or nil while the
    /// tab is between pages (ENS or onchain resolution in flight). Set by
    /// the tab once it can be referenced; nothing is admitted before that.
    var pageURL: () -> URL? = { nil }
    private(set) var generation: UInt64 = 0
    /// Whose document the main frame has, which is who hears of events. That
    /// isn't always what the address bar names: while another page is on its
    /// way, or the user is asked about one, it is that page.
    private(set) var listener: OriginIdentity?

    /// The main frame committed a new document. Replies to anything the
    /// previous document asked are dropped from now on.
    func documentCommitted(_ url: URL?) {
        generation &+= 1
        listener = OriginIdentity.from(displayURL: url.map(BrowserTab.presented))
    }

    /// The id the bridge should carry through its handlers for this page
    /// request, or nil when the message must be ignored.
    func admit(_ message: WKScriptMessage, pageID: Int, bridge: String) -> Int? {
        let frame = message.frameInfo
        guard frame.isMainFrame else {
            log.notice("[\(bridge, privacy: .public)] dropped a request from a sub-frame (\(Self.describe(frame.securityOrigin), privacy: .public))")
            return nil
        }
        let sender = frame.securityOrigin
        let url = pageURL()
        guard Self.sameOrigin(
            senderProtocol: sender.protocol, senderHost: sender.host, senderPort: sender.port, pageURL: url
        ) else {
            log.notice("[\(bridge, privacy: .public)] dropped a request from \(Self.describe(sender), privacy: .public): the tab acts for \(url?.absoluteString ?? "no page", privacy: .public)")
            return nil
        }
        return Self.tag(pageID: pageID, generation: generation)
    }

    /// True while the document that sent `taggedID` is still the page.
    func isCurrent(_ taggedID: Int) -> Bool {
        Self.generation(of: taggedID) == Self.packed(generation)
    }

    // MARK: - Pure helpers (unit-tested)

    /// Page request ids are a per-document counter; anything outside 32
    /// bits is not one the preload produced.
    static let pageIDRange = 0..<(1 << 32)

    /// Packs the document generation above the page's 32-bit request id,
    /// so handlers carry one opaque `Int` and the reply channel can both
    /// recover the page's id and tell whether its document is still there.
    static func tag(pageID: Int, generation: UInt64) -> Int? {
        guard pageIDRange.contains(pageID) else { return nil }
        return packed(generation) << 32 | pageID
    }

    static func pageID(of taggedID: Int) -> Int {
        taggedID & 0xFFFF_FFFF
    }

    static func generation(of taggedID: Int) -> Int {
        taggedID >> 32
    }

    /// 31 bits, so the packed id stays a positive `Int`; wraps after
    /// 2^31 documents in one tab.
    private static func packed(_ generation: UInt64) -> Int {
        Int(generation & 0x7FFF_FFFF)
    }

    /// Whether a frame's security origin is the origin of `pageURL`.
    /// WebKit reports a default port as 0 and lower-cases special-scheme
    /// hosts; an opaque origin (empty protocol) never matches.
    static func sameOrigin(
        senderProtocol: String, senderHost: String, senderPort: Int, pageURL: URL?
    ) -> Bool {
        guard !senderProtocol.isEmpty,
              let pageURL,
              let scheme = pageURL.scheme?.lowercased(),
              let host = pageURL.host(percentEncoded: true) else { return false }
        guard scheme == senderProtocol.lowercased(),
              host.lowercased() == senderHost.lowercased() else { return false }
        return normalizedPort(pageURL.port, scheme: scheme) == normalizedPort(senderPort, scheme: scheme)
    }

    private static func normalizedPort(_ port: Int?, scheme: String) -> Int {
        switch (scheme, port) {
        case (_, nil), (_, 0): return 0
        case ("http", 80), ("ws", 80), ("https", 443), ("wss", 443): return 0
        case (_, let port?): return port
        }
    }

    private static func describe(_ origin: WKSecurityOrigin) -> String {
        guard !origin.protocol.isEmpty else { return "an opaque origin" }
        return origin.port == 0
            ? "\(origin.protocol)://\(origin.host)"
            : "\(origin.protocol)://\(origin.host):\(origin.port)"
    }
}
