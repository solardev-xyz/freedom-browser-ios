import Colibri
import Foundation

/// Reads chain data with proofs from a remote prover, which are checked on
/// this device.
@MainActor
protocol StateProver: AnyObject {
    /// The result as JSON. Throws `ColibriError.revert` for a call that
    /// reverted, proven like any other answer.
    func prove(chainID: Int, method: String, params: String) async throws -> Data
}

/// Colibri, with the prover each chain's settings name.
@MainActor
final class ColibriProver: StateProver {
    private struct Settings: Equatable {
        let provers, servers: [String]
        let zkProof: Bool
    }

    private let chains: ChainStore
    private var clients: [Int: (settings: Settings, client: Colibri)] = [:]

    init(chains: ChainStore) { self.chains = chains }

    func prove(chainID: Int, method: String, params: String) async throws -> Data {
        let result = try await client(chainID).rpc(method: method, params: params)
        guard JSONSerialization.isValidJSONObject([result]) else {
            throw ColibriError.rpcError("unreadable result")
        }
        return try JSONSerialization.data(withJSONObject: result, options: .fragmentsAllowed)
    }

    private func client(_ chainID: Int) -> Colibri {
        let policy = chains.policy(forChainID: chainID)
        let settings = Settings(
            provers: Self.provers(chainID, policy), servers: chains.rpcURLs(forChainID: chainID), zkProof: policy.zkProof
        )
        if let known = clients[chainID], known.settings == settings { return known.client }
        let client = Colibri()
        client.chainId = UInt64(chainID)
        client.provers = settings.provers
        client.eth_rpcs = settings.servers
        client.zkProof = settings.zkProof
        client.privacyMode = .basic
        client.maxLatestAgeSeconds = 60
        client.skipForkSchedule = ColibriDiskStorage.skipForkSchedule
        clients[chainID] = (settings, client)
        return client
    }

    /// The prover used for Ethereum unless the user names another.
    static let mainnetProver = "https://mainnet1.colibri-proof.tech"

    /// The user's own, or else the default ones.
    static func provers(_ chainID: Int, _ policy: ChainAccessPolicy) -> [String] {
        if let own = policy.trimmedProverURL { return [own] }
        return chainID == Chain.mainnetID ? [mainnetProver] : Colibri.defaultProvers(for: UInt64(chainID))
    }
}
