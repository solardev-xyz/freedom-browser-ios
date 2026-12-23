import CryptoKit
import Foundation
import Synchronization

/// Counters the engine raises with every change it is told about names
/// (freedom-core design 0004, Generations).
nonisolated struct NamingGenerations: Decodable, Equatable, Sendable {
    var ens: Int?
    var tezos: Int?
    var lifecycle: Int?

    mutating func adopt(_ newer: Self) {
        func later(_ part: KeyPath<Self, Int?>) -> Int? { [self[keyPath: part], newer[keyPath: part]].compactMap(\.self).max() }
        self = Self(ens: later(\.ens), tezos: later(\.tezos), lifecycle: later(\.lifecycle))
    }

    /// Whether a change came after `other`, in what `other` rests on.
    func isNewer(than other: Self?) -> Bool {
        [\Self.ens, \.tezos, \.lifecycle].contains { part in
            guard let mine = self[keyPath: part], let theirs = other?[keyPath: part] else { return false }
            return mine > theirs
        }
    }
}

/// The servers one run of the engine may ask for, and how recent its
/// requests must be. The engine knows each server by a reference only: what
/// it logs or reports names none.
nonisolated final class CoreEndpoints: Sendable {
    enum Purpose: Sendable {
        case names
        case tezos
    }

    private let key = SymmetricKey(size: .bits256)
    private let known = Mutex<[Purpose: [String: URL]]>([:])
    private let latest = Mutex(NamingGenerations())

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

    // MARK: - Generations

    var generations: NamingGenerations { latest.withLock(\.self) }

    /// What the engine said when it was told of a change.
    func adopt(_ generations: NamingGenerations) { latest.withLock { $0.adopt(generations) } }

    /// Whether the engine still wants what it asked for then. It asks for
    /// nothing twice, but a request may have waited here. `scope` is what
    /// such a request rests on, so it has to say how recent that is.
    func isCurrent(_ generations: NamingGenerations?, in scope: KeyPath<NamingGenerations, Int?>) -> Bool {
        generations?[keyPath: scope] != nil && !self.generations.isNewer(than: generations)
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
