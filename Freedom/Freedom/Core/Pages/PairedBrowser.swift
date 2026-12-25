import CoreKit
import Foundation

/// A computer whose code the user has scanned. It asks for signatures and
/// payments over openlv, and the engine answers as it answers a page, but
/// always with a question to the user (freedom-core's design 0023). Nothing
/// of it stays when the connection is gone.
@MainActor
@Observable
final class PairedBrowser: PageHost {
    enum Status: Equatable {
        case idle, connecting, connected, disconnected
        case failed(String)
    }

    private(set) var status: Status = .idle
    var prompt: CorePrompt?
    /// The session the engine has for the scanned code.
    @ObservationIgnored private(set) var document: PageDocument?

    private let runtime: CoreRuntime
    private let pages: CorePages
    private let makeEngine: @MainActor () -> any OpenLVSessionEngine
    @ObservationIgnored private var engine: (any OpenLVSessionEngine)?
    /// Which scan this is. A new one ends the one before.
    @ObservationIgnored private var scans = 0

    init(
        runtime: CoreRuntime, pages: CorePages,
        makeEngine: @escaping @MainActor () -> any OpenLVSessionEngine = { WebViewOpenLVEngine() }
    ) {
        (self.runtime, self.pages, self.makeEngine) = (runtime, pages, makeEngine)
    }

    var isActive: Bool { status == .connecting || status == .connected }

    /// The `openlv://` link in what the user scanned or pasted, or in a link
    /// that opened the app: it can be the link itself, or sit behind the `#`
    /// of the page the code leads to.
    static func link(in text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("openlv://") { return text }
        guard let hash = text.firstIndex(of: "#") else { return nil }
        let fragment = String(text[text.index(after: hash)...])
        let link = fragment.removingPercentEncoding ?? fragment
        return link.lowercased().hasPrefix("openlv://") ? link : nil
    }

    /// The computer makes a code for each thing it wants, so the last one
    /// scanned is the one that counts.
    func start(uri: String) async throws {
        let engine = engine ?? makeEngine()
        self.engine = engine
        stop()
        scans += 1
        let scan = scans
        status = .connecting
        do {
            let opened: Opened = try await runtime.run().session.request("remote.open", as: .chrome, deadline: .immediate)
            guard scan == scans else { return }
            document = PageDocument(navigation: opened.session, site: .pairedBrowser)
            engine.requestHandler = { [weak self] method, params in
                await self?.answer(method, params, in: opened.session) ?? .error(code: 4900, message: "Disconnected")
            }
            engine.statusHandler = { [weak self] in self?.connectionChanged($0) }
            try await engine.start(uri: uri)
        } catch {
            guard scan == scans else { return }
            end()
            let isEarly = (error as? CoreError)?.code == "old_app_pending"
            status = .failed(isEarly ? "Open your wallet once, then scan the code again." : "Couldn't start the connection.")
            throw error
        }
    }

    func stop() {
        scans += 1
        engine?.stop()
        end()
        status = .idle
    }

    private func answer(_ method: String, _ params: [Any], in session: Int) async -> OpenLVResponse {
        guard document?.navigation == session else { return .error(code: 4900, message: "Disconnected") }
        guard let params = JSONValue(params) else { return .error(code: -32602, message: "Invalid parameters") }
        return switch await pages.request(method, params, ofPaired: self) {
        case .result(let result): .result(result.foundation)
        case .error(let refusal): .error(code: refusal.code, message: refusal.message)
        }
    }

    /// Its question goes, and what it asked for isn't answered any more.
    private func end() {
        guard let session = document?.navigation else { return }
        document = nil
        prompt?.decide(.closed(.closed))
        Task { [runtime] in
            let _: CoreSession.Nothing? = try? await runtime.run().session
                .request("remote.close", Opened(session: session), as: .chrome, deadline: .immediate)
        }
    }

    private func connectionChanged(_ change: OpenLVEngineStatus) {
        switch change {
        case .connecting: status = .connecting
        case .connected: status = .connected
        case .disconnected(let reason):
            end()
            switch status {
            // It never came about, and openlv may say why.
            case .connecting: status = .failed(reason ?? "Couldn't connect to your browser.")
            case .failed: break
            default: status = .disconnected
            }
        case .failed(let message):
            end()
            status = .failed(message)
        }
    }

    /// openlv has no way to tell the computer anything it didn't ask for.
    func hear(_: PageEvent) {}
}

nonisolated private struct Opened: Codable, Sendable { let session: Int }
