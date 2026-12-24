import Foundation

/// Per-(account, chain) pending-nonce cache. Two consecutive sends within
/// the same tab of RPC visibility would otherwise both fetch the same
/// `eth_getTransactionCount("pending")` value and collide. A nonce counts as
/// used from the moment its transaction is handed on, and until the chain
/// says more.
@MainActor
final class NonceTracker {
    private struct Key: Hashable {
        let address: String
        let chainID: Int
    }

    private var cache: [Key: Int] = [:]
    private let rpc: WalletRPC

    init(rpc: WalletRPC) {
        self.rpc = rpc
    }

    /// Returns the next nonce to use. Fetches from chain on first call; on
    /// subsequent calls, reuses the cached value if it's ahead of what the
    /// chain reports (our pending tx hasn't propagated yet).
    func next(for address: String, on chain: Chain) async throws -> Int {
        let key = Key(address: address.lowercased(), chainID: chain.id)
        let fromChain = try await fetchPendingNonce(address: address, on: chain)
        if let cached = cache[key], cached > fromChain {
            return cached
        }
        cache[key] = fromChain
        return fromChain
    }

    /// Whether a later transaction has it, or the chain counts it as used.
    func isTaken(_ nonce: Int, for address: String, on chain: Chain) -> Bool {
        cache[Key(address: address.lowercased(), chainID: chain.id)].map { $0 > nonce } ?? false
    }

    /// Takes the nonce of a transaction about to be sent, if it is the next
    /// one. A page may have named another: an earlier one is replaced, and
    /// one further on leaves the next one free.
    func take(_ nonce: Int, for address: String, on chain: Chain) -> Bool {
        let key = Key(address: address.lowercased(), chainID: chain.id)
        guard cache[key] == nonce else { return false }
        cache[key] = nonce + 1
        return true
    }

    /// The transaction surely wasn't sent. If another took the next nonce
    /// meanwhile, this one stays taken.
    func giveBack(_ nonce: Int, for address: String, on chain: Chain) {
        let key = Key(address: address.lowercased(), chainID: chain.id)
        if cache[key] == nonce + 1 { cache[key] = nonce }
    }

    private func fetchPendingNonce(address: String, on chain: Chain) async throws -> Int {
        guard let count = Hex.int(try await rpc.transactionCount(of: address, on: chain)), count >= 0 else {
            throw ChainFailure.unreadable
        }
        return count
    }
}
