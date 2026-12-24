import Foundation

/// What the wallet asks a chain for, with typed answers.
@MainActor
struct WalletRPC {
    let chains: any ChainAccess

    func balance(of address: String, on chain: Chain) async throws -> String {
        try await call("eth_getBalance", [.string(address), "latest"], on: chain)
    }

    /// What a contract's function returns.
    func call(_ contract: String, _ data: String, on chain: Chain) async throws -> String {
        try await call("eth_call", [["to": .string(contract), "data": .string(data)], "latest"], on: chain)
    }

    /// Counts transactions still waiting too, so the next one doesn't take
    /// the number of one that was just sent.
    func transactionCount(of address: String, on chain: Chain) async throws -> String {
        try await call("eth_getTransactionCount", [.string(address), "pending"], on: chain)
    }

    func estimateGas(
        from: String, to: String, valueHex: String, dataHex: String, on chain: Chain
    ) async throws -> String {
        let transaction: JSONValue = [
            "from": .string(from), "to": .string(to), "value": .string(valueHex), "data": .string(dataHex),
        ]
        return try await call("eth_estimateGas", [transaction], on: chain)
    }

    /// The fields the transaction history keeps from `eth_getTransactionReceipt`.
    struct TransactionReceipt: Decodable, Equatable {
        let transactionHash: String?
        /// `0x1` success, `0x0` reverted.
        let status: String?
        let blockNumber: String?
        let gasUsed: String?
        let effectiveGasPrice: String?

        /// Whether the transaction did what it was for. Nil for a receipt
        /// that doesn't say, or names no block: it isn't settled then.
        var hasSucceeded: Bool? {
            guard blockNumber.flatMap(Hex.int) != nil, let status = status.flatMap(Hex.int), [0, 1].contains(status) else {
                return nil
            }
            return status == 1
        }
    }

    /// Nil while the transaction isn't in a block. Another one's receipt says
    /// nothing about it.
    func getTransactionReceipt(hash: String, on chain: Chain) async throws -> TransactionReceipt? {
        let answer = try await chains.read(
            ChainAsk(chainID: chain.id, method: "eth_getTransactionReceipt", params: [.string(hash)])
        )
        guard !answer.isNull else { return nil }
        let receipt: TransactionReceipt = try answer.value()
        guard receipt.transactionHash?.lowercased() == hash.lowercased() else { throw ChainFailure.unreadable }
        return receipt
    }

    private func call<Value: Decodable>(_ method: String, _ params: [JSONValue], on chain: Chain) async throws -> Value {
        try await chains.read(ChainAsk(chainID: chain.id, method: method, params: params)).value()
    }
}
