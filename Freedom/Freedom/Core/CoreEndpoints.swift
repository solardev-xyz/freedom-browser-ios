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
    /// A server the user or the app chose, and all it may be asked for.
    struct Server: Hashable, Sendable {
        enum Purpose: Hashable, Sendable {
            case names
            case tezos
            /// A chain's data, by the chain's ID.
            case chain(Int)
            /// The proofs for it.
            case prover(Int)
        }

        let url: URL
        let purpose: Purpose
    }

    private struct State {
        var names: [String: Server] = [:]
        var chains: [String: Server] = [:]
        var naming = NamingGenerations()
        var chainGenerations: [Int: Int] = [:]
    }

    private let key = SymmetricKey(size: .bits256)
    private let state = Mutex(State())

    /// The same server has the same reference for as long as the engine
    /// runs, and no other.
    func reference(to server: Server) -> String {
        let text = "\(server.purpose) \(server.url.absoluteString)"
        let code = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
        return "e" + code.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The servers the engine may ask about names from now on. A request for
    /// one that was taken out fails, whenever the engine made it.
    func allowForNames(_ servers: [Server]) {
        let named = byReference(servers)
        state.withLock { $0.names = named }
    }

    /// The same for chain data.
    func allowForChains(_ servers: [Server]) {
        let named = byReference(servers)
        state.withLock { $0.chains = named }
    }

    private func byReference(_ servers: [Server]) -> [String: Server] {
        Dictionary(servers.map { (reference(to: $0), $0) }) { first, _ in first }
    }

    func server(_ reference: String) -> Server? {
        state.withLock { $0.names[reference] ?? $0.chains[reference] }
    }

    /// The host to show for a server in an answer.
    func host(_ server: Wire.Server) -> String {
        switch server {
        case .label(let label): return label
        case .reference(let reference):
            guard let url = self.server(reference)?.url, let host = url.host() else { return "a server" }
            return url.port.map { "\(host):\($0)" } ?? host
        }
    }

    /// `text` without the address of any server beyond its host, and without
    /// the keys that are in the user's. A server quotes both at times.
    func withoutSecrets(_ text: String) -> String {
        let urls = state.withLock { state in (Array(state.names.values) + Array(state.chains.values)).map(\.url) }
        var secrets: Set<String> = []
        for url in urls {
            var parts = url.pathComponents
            parts += url.query()?.split { "&=".contains($0) }.map(String.init) ?? []
            parts += [url.user(), url.password()].compactMap(\.self)
            secrets.formUnion(parts.filter { $0.count >= 12 })
        }
        // The longest first, or one that is in another leaves its rest.
        let without = secrets.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: "…") }
        return without.replacing(/(https?|wss?):\/\/(?:[^\s\/?#@"'<>]*@)?([^\s\/?#"'<>]+)[^\s"'<>]*/) { "\($0.1)://\($0.2)" }
    }

    // MARK: - Generations

    var generations: NamingGenerations { state.withLock(\.naming) }

    /// What the engine said when it was told of a change.
    func adopt(_ generations: NamingGenerations) { state.withLock { $0.naming.adopt(generations) } }

    /// Whether the engine still wants what it asked for then. It asks for
    /// nothing twice, but a request may have waited here. `scope` is what
    /// such a request rests on, so it has to say how recent that is.
    func isCurrent(_ generations: NamingGenerations?, in scope: KeyPath<NamingGenerations, Int?>) -> Bool {
        generations?[keyPath: scope] != nil && !self.generations.isNewer(than: generations)
    }

    /// The number of a chain's settings: the engine counts them up with each
    /// change. Nil for a chain it doesn't have, or doesn't have any more.
    func generation(ofChain id: Int) -> Int? { state.withLock { $0.chainGenerations[id] } }

    /// Whether something still counts that the engine asked for, or said,
    /// under these settings. Newer ones than the app has seen do.
    func isCurrent(_ generation: Int, ofChain id: Int) -> Bool {
        self.generation(ofChain: id).map { generation >= $0 } ?? false
    }

    func adopt(chains: [Int: Int]) { state.withLock { $0.chainGenerations = chains } }

    // MARK: - Providers

    /// The most servers the engine takes for names, or for one chain.
    static let maxServers = 64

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
