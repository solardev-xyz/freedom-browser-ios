import Foundation

/// The wallet's own reads, with typed answers, and its sends.
@MainActor
struct WalletRPC {
    let chains: any ChainReading
    let sender: TransactionSender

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
        /// `0x1` success, `0x0` reverted (post-Byzantium).
        let status: String?
        let blockNumber: String?
        let gasUsed: String?
        let effectiveGasPrice: String?

        var succeeded: Bool { status?.lowercased() == "0x1" }
    }

    /// Nil while the transaction isn't in a block.
    func getTransactionReceipt(hash: String, on chain: Chain) async throws -> TransactionReceipt? {
        let answer = try await chains.read(
            ChainAsk(chainID: chain.id, method: "eth_getTransactionReceipt", params: [.string(hash)])
        )
        return answer.isNull ? nil : try answer.value()
    }

    func sendRawTransaction(rawHex: String, on chain: Chain) async throws -> String {
        try await sender.send(rawHex, onChain: chain.id)
    }

    private func call<Value: Decodable>(_ method: String, _ params: [JSONValue], on chain: Chain) async throws -> Value {
        try await chains.read(ChainAsk(chainID: chain.id, method: method, params: params)).value()
    }
}
