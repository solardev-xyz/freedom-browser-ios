import CoreKit
import Foundation
import MyotisKit
import OSLog
import web3

private let log = Logger(subsystem: "com.browser.Freedom", category: "ChainData")

/// Sends signed transactions, by the ways the chain's settings allow and in
/// their order. freedom-core takes this over together with nonces and the
/// record of what was sent; until then it stays here.
@MainActor
final class TransactionSender {
    /// It may be on its way, so it mustn't simply be sent again: a new one
    /// could pay a second time.
    struct Uncertain: LocalizedError {
        let hash: String

        var errorDescription: String? {
            "It isn't certain whether the transaction was sent. It may still go through: check the explorer before you send again."
        }
    }

    private let chains: ChainStore
    private let settings: SettingsStore
    private let myotis: any LightClient
    private let http: CoreHTTP

    init(chains: ChainStore, settings: SettingsStore, myotis: any LightClient, http: CoreHTTP = CoreHTTP()) {
        self.chains = chains
        self.settings = settings
        self.myotis = myotis
        self.http = http
    }

    /// Returns the transaction's hash once it is sent. Throws a
    /// `ChainFailure` when it wasn't, and `Uncertain` when nobody can say.
    func send(_ raw: String, onChain chainID: Int) async throws -> String {
        guard let bytes = raw.web3.hexData, !bytes.isEmpty else {
            throw ChainFailure(message: "Not a transaction", code: -32602)
        }
        let hash = bytes.web3.keccak256.web3.hexString
        var failure = ChainFailure(message: "No way to send a transaction is set up for this chain")
        for way in chains.policy(forChainID: chainID).sanitized(forChainID: chainID).broadcastOrder {
            do {
                switch way {
                case .myotis: try await gossip(raw, hash, onChain: chainID)
                case .direct: try await post(raw, hash, onChain: chainID)
                case .colibri, .quorum: continue
                }
                log.info("[chain-data] sent on chain \(chainID) via \(way.rawValue, privacy: .public)")
                return hash
            } catch let refusal as ChainFailure {
                // A verdict on the transaction itself won't change.
                guard refusal.code == nil else { throw refusal }
                failure = refusal
            }
        }
        throw failure
    }

    /// The light client tells its peers.
    private func gossip(_ raw: String, _ hash: String, onChain chainID: Int) async throws {
        let chainId = UInt64(chainID)
        guard settings.isMyotisEnabled(chainID: chainID), myotis.isReady(chainId: chainId) else {
            throw ChainFailure(message: "The light client isn't ready")
        }
        switch await myotis.sendRawTransaction(chainId: chainId, rawHex: raw) {
        case .sent: return
        case .refused(let code, let reason): throw ChainFailure(message: reason, code: code)
        case .notRunning: throw ChainFailure(message: "The light client isn't running")
        case .uncertain(let reason):
            log.error("[chain-data] the light client can't say what became of a transaction: \(reason, privacy: .public)")
            throw Uncertain(hash: hash)
        }
    }

    private struct Answer: Decodable {
        struct Failure: Decodable { let code: Int; let message: String }

        let result: String?
        let error: Failure?
    }

    /// The chain's servers, one after the other until one has taken it.
    private func post(_ raw: String, _ hash: String, onChain chainID: Int) async throws {
        let servers = chains.rpcURLs(forChainID: chainID).compactMap(URL.init(server:))
        guard !servers.isEmpty else { throw ChainFailure(message: "The chain has no server") }
        let body = #"{"jsonrpc":"2.0","id":1,"method":"eth_sendRawTransaction","params":["\#(raw)"]}"#
        let timeout = Duration.milliseconds(chains.policy(forChainID: chainID).quorumTimeoutMs)
        var refusals: [Answer.Failure] = []
        // A server that had it and didn't say so may have passed it on.
        var mayBeSent = false
        for server in servers {
            do {
                let reply = try await Task { try await http.once(server, body, upTo: 1 << 20) }
                    .value(by: .now + max(timeout, .milliseconds(ChainAccessPolicy.minimumTimeoutMs)))
                guard (200..<300).contains(reply.status) else {
                    // It turned the request away, unless it broke over it.
                    if reply.status >= 500 { mayBeSent = true }
                    continue
                }
                guard let answer = try? JSONDecoder().decode(Answer.self, from: reply.body) else {
                    mayBeSent = true
                    continue
                }
                if answer.result != nil { return }
                guard let refusal = answer.error else {
                    mayBeSent = true
                    continue
                }
                if refusal.message.contains(/already known|known transaction|already imported|already exists/.ignoresCase()) {
                    return
                }
                refusals.append(refusal)
            } catch is CoreHTTP.NotReached {
                continue
            } catch let error where !(error is CancellationError) {
                mayBeSent = true
            }
        }
        if mayBeSent { throw Uncertain(hash: hash) }
        // -32000 is a node's verdict on a transaction. Other codes may only
        // be about the server.
        guard let refusal = refusals.first(where: { $0.code == -32000 }) ?? refusals.first else {
            throw ChainFailure(message: "None of the chain's servers could be reached")
        }
        throw ChainFailure(message: refusal.message, code: refusal.code)
    }
}
