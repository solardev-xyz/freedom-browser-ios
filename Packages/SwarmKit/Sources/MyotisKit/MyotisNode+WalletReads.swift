import Foundation
import FreedomMobile

/// A read of proven state at the chain's verified head. A transaction is
/// JSON, as `eth_call` takes one: each of its fields is applied, or the read
/// is refused.
public enum MyotisRead: Sendable, Equatable {
    case account(address: String)
    case code(address: String)
    case storage(address: String, slot: String)
    case call(transaction: String)
    case gas(transaction: String)
    case fees
}

/// What became of a signed transaction the light client was given.
public enum MyotisBroadcastOutcome: Sendable, Equatable {
    case sent(hash: String)
    /// Refused before anything was sent, with the code a node would give.
    case refused(code: Int, reason: String)
    /// No light client runs for the chain, so nothing was sent.
    case notRunning
    /// It may have been sent.
    case uncertain(reason: String)

    public static func decode(_ json: String) -> MyotisBroadcastOutcome {
        struct Answer: Decodable {
            let txHash, status, reason, error: String?
            let code: Int?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(json.utf8)) else {
            return .uncertain(reason: "undecodable broadcast response")
        }
        if let hash = answer.txHash { return .sent(hash: hash) }
        if answer.status == "rejected" {
            return .refused(code: -32000, reason: answer.reason ?? "transaction rejected")
        }
        // Bytes that are no transaction it passes on. No other error says
        // that nothing was sent.
        if let error = answer.error, answer.code == -32602 { return .refused(code: -32602, reason: error) }
        return .uncertain(reason: answer.error ?? "broadcast response missing txHash")
    }
}

extension MyotisNode {
    /// The engine's own JSON for a read, its errors included. Nil when no
    /// engine runs for the chain, or it had nothing to say. A read can't be
    /// cancelled.
    public func read(chainId: UInt64, _ read: MyotisRead) async -> String? {
        guard let handle = runningHandle(chainId: chainId) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            switch read {
            case .account(let address):
                Self.takeString(myotis_request_account_json(handle, address, "latest"))
            case .code(let address):
                Self.takeString(myotis_get_code_json(handle, address, "latest"))
            case .storage(let address, let slot):
                Self.takeString(myotis_get_storage_at_json(handle, address, slot, "latest"))
            case .call(let transaction):
                Self.takeString(myotis_eth_call_tx_json(handle, transaction, "latest", ""))
            case .gas(let transaction):
                Self.takeString(myotis_estimate_gas_tx_json(handle, transaction, "latest", ""))
            case .fees:
                Self.takeString(myotis_fee_estimate_json(handle))
            }
        }.value
    }

    /// Gossips a signed raw transaction over devp2p: no server is asked.
    public func sendRawTransaction(chainId: UInt64, rawHex: String) async -> MyotisBroadcastOutcome {
        guard let handle = runningHandle(chainId: chainId) else { return .notRunning }
        let json = await Task.detached(priority: .userInitiated) {
            Self.takeString(myotis_send_raw_transaction_json(handle, rawHex))
        }.value
        guard let json else { return .uncertain(reason: "engine returned NULL") }
        return MyotisBroadcastOutcome.decode(json)
    }
}
