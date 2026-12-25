import WebKit
import XCTest
@testable import Freedom

/// Full-protocol test against the real desktop host: the vendored
/// openlv SDK in the hidden WKWebView ↔ local MQTT signaling ↔ WebRTC
/// ↔ a Chromium page running the same SDK in the host role (Node has
/// no WebRTC).
///
/// Needs the harness from the freedom-browser repo running on the Mac —
/// run via `scripts/openlv-e2e.sh`, which boots it and passes
/// `OPENLV_HARNESS_URL` through to this process. Skips otherwise, so
/// the normal suite stays offline.
///
/// The host sends the exact sequence a desktop signing job produces:
/// eth_requestAccounts → wallet_switchEthereumChain pre-flight →
/// personal_sign. The first test answers with canned values and asserts the
/// host recorded them verbatim, which proves envelopes, encryption, signaling
/// and transport end to end. The others have the whole app behind it.
@MainActor
final class OpenLVHarnessTests: XCTestCase {
    /// The phrase that anvil and hardhat give what they have.
    private let hardhatMnemonic = "test test test test test test test test test test test junk"
    private let hardhatAccount0 = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
    private static let account = "0x1111111111111111111111111111111111111111"
    private static let signature = "0x" + String(repeating: "ab", count: 65)

    func testDesktopHostSessionEndToEnd() async throws {
        guard let base = ProcessInfo.processInfo.environment["OPENLV_HARNESS_URL"] else {
            throw XCTSkip("OPENLV_HARNESS_URL not set — run scripts/openlv-e2e.sh")
        }

        let uri = try await fetchURI(base: base)
        XCTAssertTrue(uri.hasPrefix("openlv://"), "harness returned a non-openlv URI: \(uri)")

        let engine = WebViewOpenLVEngine()
        defer {
            engine.webView.removeFromSuperview()
            engine.stop()
        }
        attachToKeyWindow(engine.webView)

        var statuses: [OpenLVEngineStatus] = []
        engine.statusHandler = { statuses.append($0) }
        engine.requestHandler = { method, _ in
            switch method {
            case "eth_requestAccounts":
                return .result([Self.account])
            case "wallet_switchEthereumChain":
                return .result(NSNull())
            case "personal_sign":
                return .result(Self.signature)
            default:
                return .error(code: 4200, message: "Method not supported: \(method)")
            }
        }

        try await engine.start(uri: uri)

        let state = try await pollUntilDone(base: base, timeout: 90)
        XCTAssertNil(state["error"] as? String)
        XCTAssertTrue(statuses.contains(.connected), "engine never reported connected; saw \(statuses)")

        let exchanges = state["exchanges"] as? [[String: Any]] ?? []
        XCTAssertEqual(exchanges.map { $0["method"] as? String },
                       ["eth_requestAccounts", "wallet_switchEthereumChain", "personal_sign"])

        func response(_ index: Int) -> [String: Any]? {
            exchanges.indices.contains(index) ? exchanges[index]["response"] as? [String: Any] : nil
        }
        XCTAssertEqual(response(0)?["result"] as? [String], [Self.account])
        XCTAssertTrue(response(1)?.keys.contains("result") ?? false,
                      "chain switch should resolve with a (null) result, got \(String(describing: response(1)))")
        XCTAssertEqual(response(2)?["result"] as? String, Self.signature)
    }

    /// The user, who agrees to everything the computer asks for.
    private func agrees(to browser: PairedBrowser) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                switch browser.prompt?.kind {
                case .connect: browser.prompt?.decide(.approved(["walletIndex": 0]))
                case nil: break
                default: browser.prompt?.decide(.approved(["alwaysAllow": false]))
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The same wire, with the app and its engine at the end of it. Who
    /// signed is what the desktop checks too.
    func testThePhoneSigns() async throws {
        guard let base = ProcessInfo.processInfo.environment["OPENLV_HARNESS_URL"] else {
            throw XCTSkip("OPENLV_HARNESS_URL not set — run scripts/openlv-e2e.sh")
        }
        let phone = try await ScriptedPhone(phrase: hardhatMnemonic)
        let browser = PairedBrowser(runtime: phone.runtime, pages: phone.pages)
        let user = agrees(to: browser)
        let state: [String: Any]
        do {
            try await browser.start(uri: fetchURI(base: base))
            state = try await pollUntilDone(base: base, timeout: 90)
        }
        user.cancel()
        browser.stop()
        await phone.end()
        XCTAssertNil(state["error"] as? String)

        let exchanges = state["exchanges"] as? [[String: Any]] ?? []
        XCTAssertEqual(exchanges.map { $0["method"] as? String },
                       ["eth_requestAccounts", "wallet_switchEthereumChain", "personal_sign"])
        let accounts = (exchanges.first?["response"] as? [String: Any])?["result"] as? [String]
        XCTAssertEqual(accounts, [hardhatAccount0])
        let signature = (exchanges.last?["response"] as? [String: Any])?["result"] as? String
        XCTAssertEqual(try PersonalSignature.signer(of: "freedom openlv ios harness", XCTUnwrap(signature)), hardhatAccount0)
    }

    /// The engine builds, signs and sends the payment. That it is right shows
    /// in a chain that takes it: a local anvil (chain 100, with accounts that
    /// have something), which scripts/openlv-e2e.sh starts.
    func testAPaymentGetsIntoABlock() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let base = env["OPENLV_HARNESS_URL"] else {
            throw XCTSkip("OPENLV_HARNESS_URL not set — run scripts/openlv-e2e.sh")
        }
        guard let anvil = env["OPENLV_ANVIL_URL"], !anvil.isEmpty else {
            throw XCTSkip("OPENLV_ANVIL_URL not set — anvil unavailable")
        }
        let phone = try await ScriptedPhone(phrase: hardhatMnemonic, server: anvil)
        let browser = PairedBrowser(runtime: phone.runtime, pages: phone.pages)
        let user = agrees(to: browser)
        try await browser.start(uri: fetchURI(base: base, mode: "tx"))
        let state = try await pollUntilDone(base: base, timeout: 90)
        user.cancel()
        browser.stop()
        await phone.end()
        XCTAssertNil(state["error"] as? String)

        let exchanges = state["exchanges"] as? [[String: Any]] ?? []
        XCTAssertEqual(exchanges.map { $0["method"] as? String },
                       ["eth_requestAccounts", "wallet_switchEthereumChain", "eth_sendTransaction"])
        let answer = exchanges.last?["response"] as? [String: Any]
        let hash = try XCTUnwrap(answer?["result"] as? String, "no hash: \(String(describing: answer))")
        XCTAssertEqual(hash.count, 66)
        let receipt = try await pollReceipt(anvil: anvil, hash: hash, timeout: 30)
        XCTAssertEqual(receipt["status"] as? String, "0x1", "it's in a block, but failed")
        XCTAssertNotNil(receipt["blockNumber"])
    }

    private func pollReceipt(
        anvil: String, hash: String, timeout: TimeInterval
    ) async throws -> [String: Any] {
        let url = try XCTUnwrap(URL(string: anvil))
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1,
                "method": "eth_getTransactionReceipt", "params": [hash],
            ])
            let (data, _) = try await URLSession.shared.data(for: request)
            let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let receipt = envelope?["result"] as? [String: Any] {
                return receipt
            }
            if Date() > deadline {
                XCTFail("tx \(hash) never got a receipt — not mined")
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: - Harness control surface

    private func fetchJSON(_ url: URL) async throws -> [String: Any] {
        let (data, _) = try await URLSession.shared.data(from: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Each test consumes one host session; `/reset` reloads the host
    /// page, and the fresh session's URI appears shortly after. `mode`
    /// picks the request sequence the host sends (nil: personal_sign;
    /// "tx": eth_sendTransaction).
    private func fetchURI(base: String, mode: String? = nil) async throws -> String {
        let reset = mode.map { "\(base)/reset?mode=\($0)" } ?? "\(base)/reset"
        _ = try? await fetchJSON(XCTUnwrap(URL(string: reset)))
        let url = try XCTUnwrap(URL(string: "\(base)/uri"))
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let uri = (try? await fetchJSON(url))?["uri"] as? String { return uri }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        // The harness is up (env var set) but broken — that's a failure,
        // not a skip.
        XCTFail("harness never produced a session URI after reset")
        throw CancellationError()
    }

    private func pollUntilDone(base: String, timeout: TimeInterval) async throws -> [String: Any] {
        let url = try XCTUnwrap(URL(string: "\(base)/state"))
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let state = try await fetchJSON(url)
            let phase = state["phase"] as? String
            if phase == "done" || phase == "error" { return state }
            if Date() > deadline {
                XCTFail("harness never reached done; last state: \(state)")
                return state
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}
