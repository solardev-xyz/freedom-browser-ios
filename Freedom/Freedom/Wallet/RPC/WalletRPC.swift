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

    private func call<Value: Decodable>(_ method: String, _ params: [JSONValue], on chain: Chain) async throws -> Value {
        try await chains.read(ChainAsk(chainID: chain.id, method: method, params: params)).value()
    }
}
