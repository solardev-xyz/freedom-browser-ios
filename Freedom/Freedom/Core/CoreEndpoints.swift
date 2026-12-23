import CryptoKit
import Foundation
import Synchronization

/// The servers one run of the engine may ask for. The engine knows each by
/// a reference only: what it logs or reports names no server.
nonisolated final class CoreEndpoints: Sendable {
    enum Purpose: Sendable {
        case names
        case tezos
    }

    private let key = SymmetricKey(size: .bits256)
    private let known = Mutex<[Purpose: [String: URL]]>([:])

    /// The same URL has the same reference for as long as the engine runs,
    /// and no other.
    func reference(to url: URL) -> String {
        let code = HMAC<SHA256>.authenticationCode(for: Data(url.absoluteString.utf8), using: key)
        return "e" + code.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The servers the engine may use from now on. A request for one that
    /// was taken out fails, whenever the engine made it.
    func allow(_ urls: [URL], for purpose: Purpose) {
        let named = Dictionary(urls.map { (reference(to: $0), $0) }, uniquingKeysWith: { first, _ in first })
        known.withLock { $0[purpose] = named }
    }

    func url(_ reference: String, for purpose: Purpose) -> URL? {
        known.withLock { $0[purpose]?[reference] }
    }

    /// The host to show for a reference in an answer.
    func host(_ reference: String) -> String {
        let url = known.withLock { known in known.values.lazy.compactMap { $0[reference] }.first }
        guard let url, let host = url.host() else { return "a server" }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    // MARK: - Providers

    /// A number for the provider each URL reaches. A quorum counts
    /// providers: two URLs of one provider must not agree with each other
    /// (desktop's `endpoint-identity.js`).
    static func providers(of urls: [URL]) -> [Int] {
        var numbers: [String: Int] = [:]
        return urls.map { url in
            let provider = provider(of: url)
            let number = numbers[provider] ?? numbers.count
            numbers[provider] = number
            return number
        }
    }

    /// Providers that give every user a name or a key of their own.
    private static let shared = ["alchemy.com", "infura.io", "drpc.org", "drpc.live"]

    private static func provider(of url: URL) -> String {
        guard var host = url.host()?.lowercased() else { return url.absoluteString }
        while host.hasSuffix(".") { host.removeLast() }
        if isThisDevice(host) { return "localhost" }
        if let domain = shared.first(where: { host == $0 || host.hasSuffix(".\($0)") }) {
            return domain.replacing("drpc.live", with: "drpc.org")
        }
        return host
    }

    private static func isThisDevice(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host == "0.0.0.0" || host.hasPrefix("127.")
            || ["::1", "::"].contains(host) || host.hasPrefix("::ffff:127.") || host.hasPrefix("::ffff:7f")
    }
}
