import Foundation
import Observation

/// A chain as the user has set it up, and so how the engine reads it.
nonisolated struct ChainSetup: Equatable, Sendable {
    struct Server: Equatable, Sendable {
        let url: URL
        /// The user added it, so its word is theirs to trust.
        let isUsersOwn: Bool
    }

    let id: Int
    let name: String
    let policy: ChainAccessPolicy
    let servers: [Server]
    let prover: URL?
    /// The light client serves it, and the user lets it.
    let hasLightClient: Bool

    /// Whether there is anyone to ask about it.
    var hasSource: Bool { hasLightClient || prover != nil || !servers.isEmpty }

    @MainActor
    static func all(in chains: ChainStore, _ settings: SettingsStore) -> [ChainSetup] {
        chains.allChains().map { chain in
            let policy = chains.policy(forChainID: chain.id).sanitized(forChainID: chain.id)
            let usersOwn = Set(chains.userAddedRPCURLs(forChainID: chain.id))
            var seen: Set<URL> = []
            let servers = chains.rpcURLs(forChainID: chain.id).compactMap { text -> Server? in
                guard let url = URL(server: text), seen.insert(url).inserted else { return nil }
                return Server(url: url, isUsersOwn: usersOwn.contains(text))
            }
            return ChainSetup(
                id: chain.id, name: chain.displayName, policy: policy,
                servers: Array(servers.prefix(CoreEndpoints.maxServers)),
                prover: ChainAccessPolicy.supports(.colibri, chainID: chain.id)
                    ? ColibriProver.provers(chain.id, policy).first.flatMap(URL.init(server:)) : nil,
                hasLightClient: settings.isMyotisEnabled(chainID: chain.id)
            )
        }
    }
}

/// Something worked out from the app's settings, and kept until one of them
/// changes.
@MainActor
final class Derived<Value> {
    private let work: () -> Value
    private var value: Value?
    /// One of the settings is about to change.
    var onChange: (() -> Void)?

    init(_ work: @escaping () -> Value) { self.work = work }

    func callAsFunction() -> Value {
        if let value { return value }
        let value = withObservationTracking(work) { [weak self] in
            // It is about to change, here on the main actor.
            MainActor.assumeIsolated {
                self?.value = nil
                self?.onChange?()
            }
        }
        self.value = value
        return value
    }
}
