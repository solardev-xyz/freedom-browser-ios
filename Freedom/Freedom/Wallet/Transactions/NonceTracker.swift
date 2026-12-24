import Foundation

/// The nonces in use, per account and chain. Two sends in a row would
/// otherwise both get the same `eth_getTransactionCount("pending")` and
/// collide. A nonce is taken from the moment its transaction is handed on,
/// also one a page has named itself, and free again only if that surely
/// wasn't sent.
@MainActor
final class NonceTracker {
    private struct Key: Hashable {
        let address: String
        let chainID: Int
    }

    private struct Nonces {
        /// The most the chain has counted. A server that lags behind says less.
        var counted = 0
        var taken: Set<Int> = []
    }

    private var known: [Key: Nonces] = [:]
    private let rpc: WalletRPC

    init(rpc: WalletRPC) {
        self.rpc = rpc
    }

    /// The first free one from what the chain counts on.
    func next(for address: String, on chain: Chain) async throws -> Int {
        let key = Key(address: address.lowercased(), chainID: chain.id)
        let fromChain = try await fetchPendingNonce(address: address, on: chain)
        var nonces = known[key] ?? Nonces()
        nonces.counted = max(nonces.counted, fromChain)
        nonces.taken = nonces.taken.filter { $0 >= nonces.counted }
        known[key] = nonces
        var nonce = nonces.counted
        while nonces.taken.contains(nonce) { nonce += 1 }
        return nonce
    }

    /// Whether another transaction has it, or the chain counts it as used.
    func isTaken(_ nonce: Int, for address: String, on chain: Chain) -> Bool {
        guard let nonces = known[Key(address: address.lowercased(), chainID: chain.id)] else { return false }
        return nonce < nonces.counted || nonces.taken.contains(nonce)
    }

    /// Takes the nonce of a transaction about to be sent. False if one that
    /// has it is replaced: then it isn't this one's to give back.
    func take(_ nonce: Int, for address: String, on chain: Chain) -> Bool {
        known[Key(address: address.lowercased(), chainID: chain.id), default: Nonces()].taken.insert(nonce).inserted
    }

    /// The transaction that took it surely wasn't sent.
    func giveBack(_ nonce: Int, for address: String, on chain: Chain) {
        known[Key(address: address.lowercased(), chainID: chain.id)]?.taken.remove(nonce)
    }

    private func fetchPendingNonce(address: String, on chain: Chain) async throws -> Int {
        guard let count = Hex.int(try await rpc.transactionCount(of: address, on: chain)), count >= 0 else {
            throw ChainFailure.unreadable
        }
        return count
    }
}
