import Colibri
import CoreKit
import Foundation
import MyotisKit
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "ChainData")

/// The light client, as the engine uses it.
@MainActor
protocol LightClient: AnyObject {
    func isReady(chainId: UInt64) -> Bool
    /// Runs a call on proven state. It can't be cancelled.
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome
    /// The engine's own JSON for a read. It can't be cancelled either.
    func read(chainId: UInt64, _ read: MyotisRead) async -> String?
    func sendRawTransaction(chainId: UInt64, rawHex: String) async -> MyotisBroadcastOutcome
}

extension MyotisNode: LightClient {
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome {
        await ethCall(chainId: chainId, to: to, data: data)
    }
}

/// What the engine can't do itself and asks the app for: the network, the
/// light client and the prover (freedom-core designs 0004 and 0005, Requests
/// the core makes).
@MainActor
final class CoreShell {
    typealias Gateway = @Sendable (_ url: String, _ post: Data?, _ limit: Int) async throws -> (status: Int, body: Data)

    private let settings: SettingsStore
    private let myotis: any LightClient
    private let prover: any StateProver
    private let http: CoreHTTP
    private let gateway: Gateway
    private let lightClientSlots = Slots()
    private let proverSlots = Slots()

    init(
        settings: SettingsStore, myotis: any LightClient, prover: any StateProver, http: CoreHTTP = CoreHTTP(),
        gateway: @escaping Gateway = { try await CoreGateway.fetch($0, post: $1, upTo: $2) }
    ) {
        self.settings = settings
        self.myotis = myotis
        self.prover = prover
        self.http = http
        self.gateway = gateway
    }

    func handlers(_ endpoints: CoreEndpoints) -> [String: CoreSession.Handler] {
        [
            "shell.rpc": { [http] request in
                let ask: RPCAsk = try request.params()
                let server = endpoints.server(ask.endpoint)
                // Chain data's requests have one generation, names' several.
                if let generation = ask.generation, let limit = ask.max_bytes {
                    guard let server, case .chain(let chain) = server.purpose,
                          endpoints.isCurrent(generation, ofChain: chain) else { return NotSent() }
                    do {
                        return try await http.once(server.url, ask.body, upTo: limit)
                    } catch is CoreHTTP.NotReached where ask.body.contains(#""eth_sendRawTransaction""#) {
                        // What nobody has seen, nobody passes on.
                        return NotSent()
                    }
                }
                guard endpoints.isCurrent(ask.generations, in: \.ens), let server, server.purpose == .names else {
                    throw CoreRefusal.staleGeneration
                }
                return try await http.rpc(server.url, ask.body)
            },
            "shell.tezos": { [http] request in
                let ask: TezosAsk = try request.params()
                guard endpoints.isCurrent(ask.generations, in: \.tezos), let server = endpoints.server(ask.endpoint),
                      server.purpose == .tezos else { throw CoreRefusal.staleGeneration }
                return try await http.tezos(server.url, path: ask.path, post: ask.method == "POST" ? ask.body ?? "" : nil)
            },
            "shell.gateway": { [weak self, gateway] request in
                let ask: GatewayAsk = try request.params()
                guard await self?.settings.enableCcipRead == true else { throw CoreRefusal.refused }
                // Last, as the engine may have changed its mind meanwhile.
                try Task.checkCancellation()
                guard endpoints.isCurrent(ask.generations, in: \.ens) else { throw CoreRefusal.staleGeneration }
                let answer = try await gateway(
                    ask.url, ask.method == "POST" ? Data((ask.body ?? "").utf8) : nil, CoreHTTP.maxNameAnswer
                )
                let held = CoreHTTP.Held()
                guard held.take(answer.body.count) else { throw CoreRefusal.busy }
                return CoreHTTP.Reply(status: answer.status, body: answer.body, held: held)
            },
            "shell.verified": { [weak self] request in
                let ask: VerifiedAsk = try request.params()
                guard let self else { throw CoreRefusal.refused }
                if ask.chain_id == nil {
                    guard ask.myotis == "call" else { return Proven.failure("invalid_argument") }
                    return try await self.prove(try request.params(), for: endpoints)
                }
                return try await self.verify(ask, request.members(), for: endpoints)
            },
            // Only a head start for a page's content. The app has none.
            "shell.prefetch": { request in
                let ask: PrefetchAsk = try request.params()
                guard endpoints.isCurrent(ask.generations, in: \.ens) else { throw CoreRefusal.staleGeneration }
                return CoreSession.Nothing()
            },
        ]
    }

    private func prove(_ ask: ProvenAsk, for endpoints: CoreEndpoints) async throws -> Proven {
        let chain = MyotisNetwork.mainnet.chainId
        guard endpoints.isCurrent(ask.generations, in: \.lifecycle) else { throw CoreRefusal.staleGeneration }
        guard myotis.isReady(chainId: chain), lightClientSlots.take() else { return .failure("unavailable") }
        defer { lightClientSlots.give() }
        let outcome = await myotis.prove(chainId: chain, to: ask.to, data: ask.data)
        guard myotis.isReady(chainId: chain) else { return .failure("lifecycle") }
        return Proven(outcome)
    }

    // MARK: - Chain data

    /// One whole read, by the light client or the prover. The reply goes out
    /// once it has ended, whoever still waits for it.
    private func verify(
        _ ask: VerifiedAsk, _ members: CoreMembers, for endpoints: CoreEndpoints
    ) async throws -> any Encodable & Sendable {
        guard let chain = ask.chain_id, let chainId = UInt64(exactly: chain), let generation = ask.generation else {
            throw CoreRefusal.refused
        }
        guard endpoints.isCurrent(generation, ofChain: chain) else { return NotSent() }
        if ask.colibri == "request" {
            guard let method = ask.method, let params = members["params"] else { throw CoreRefusal.refused }
            return try await prove(method, String(decoding: params, as: UTF8.self), onChain: chain)
        }
        guard let kind = ask.myotis else { throw CoreRefusal.refused }
        if kind == "broadcast" { return await send(try members.read("raw"), onChain: chainId) }
        guard let read = try MyotisRead(kind, members) else { return Unread.error }
        guard myotis.isReady(chainId: chainId) else { return Unread.not_ready }
        guard lightClientSlots.take() else { return Unread.busy }
        defer { lightClientSlots.give() }
        let answer = await myotis.read(chainId: chainId, read)
        guard myotis.isReady(chainId: chainId) else { return Unread.state_changed }
        return answer.flatMap(CoreJSON.init(myotis:)) ?? Unread.error
    }

    /// The light client tells its peers. It isn't asked twice, and nobody
    /// else is unless it surely told none.
    private func send(_ transaction: String, onChain chainId: UInt64) async -> any Encodable & Sendable {
        guard myotis.isReady(chainId: chainId) else { return Unread.not_ready }
        guard !Task.isCancelled, lightClientSlots.take() else { return NotSent() }
        defer { lightClientSlots.give() }
        switch await myotis.sendRawTransaction(chainId: chainId, rawHex: transaction) {
        case .sent(let hash): return Told(hash: hash)
        // The code is the engine's own unless it is another.
        case .refused(let code, let reason):
            return Rejected(rejected: .init(reason: reason, code: code == -32602 ? code : nil))
        case .notRunning: return Unread.not_running
        case .uncertain(let reason):
            log.error("[chain-data] the light client can't say what became of a transaction: \(reason, privacy: .public)")
            return Uncertain()
        }
    }

    private func prove(
        _ method: String, _ params: String, onChain chain: Int
    ) async throws -> any Encodable & Sendable {
        // It can only prove what is in a block, and these are asked about
        // transactions that may not be.
        guard !["eth_getTransactionByHash", "eth_getTransactionReceipt"].contains(method) else { return Unread.error }
        guard proverSlots.take() else { return Unread.busy }
        defer { proverSlots.give() }
        do {
            let result = try await prover.prove(chainID: chain, method: method, params: params)
            return CoreJSON(Data(#"{"result":"#.utf8) + result + Data("}".utf8))
        } catch ColibriError.revert(let data) where data.isHexData {
            return Reverted(revert: .init(data: data))
        } catch {
            try Task.checkCancellation()
            return error.isAtCapacity ? Unread.capacity : Unread.error
        }
    }
}

/// How many operations one verifier runs. They can't be cancelled, so each
/// counts until it ends.
@MainActor
private final class Slots {
    private var free = 8

    func take() -> Bool {
        guard free > 0 else { return false }
        free -= 1
        return true
    }

    func give() { free += 1 }
}

// MARK: - What it asks and is told

nonisolated private struct RPCAsk: Decodable {
    let endpoint, body: String
    let generations: NamingGenerations?
    let generation, max_bytes: Int?
}

nonisolated private struct TezosAsk: Decodable {
    let endpoint, method, path: String
    let body: String?
    let generations: NamingGenerations?
}

nonisolated private struct GatewayAsk: Decodable {
    let url, method: String
    let body: String?
    let generations: NamingGenerations?
}

nonisolated private struct PrefetchAsk: Decodable {
    let generations: NamingGenerations?
}

nonisolated private struct ProvenAsk: Decodable {
    let to, data: String
    let generations: NamingGenerations?
}

/// What tells the verified operations apart. Only chain data's have a chain:
/// names are on Ethereum.
nonisolated private struct VerifiedAsk: Decodable {
    let myotis, colibri, method: String?
    let chain_id, generation: Int?
}

/// Nothing was asked: the engine's settings are out of date, or it names no
/// server of the chain's.
nonisolated private struct NotSent: Encodable { let not_sent = true }

nonisolated private struct Reverted: Encodable {
    struct Revert: Encodable { let data: String }

    let revert: Revert
}

/// A transaction that the light client has told its peers about.
nonisolated private struct Told: Encodable { let hash: String }

/// One that it won't, whoever asks.
nonisolated private struct Rejected: Encodable {
    struct Why: Encodable { let reason: String; let code: Int? }

    let rejected: Why
}

/// It may have told them.
nonisolated private struct Uncertain: Encodable { let uncertain = true }

/// Why there is no verified answer. The names are the engine's.
nonisolated private enum Unread: String, Encodable {
    case not_running, not_ready, state_changed, busy, capacity, error

    private enum Keys: CodingKey { case failure }

    func encode(to encoder: Encoder) throws {
        var members = encoder.container(keyedBy: Keys.self)
        try members.encode(rawValue, forKey: .failure)
    }
}

nonisolated private extension MyotisRead {
    /// Nil for arguments the light client can't take: a page may have asked
    /// for the balance of a number.
    init?(_ kind: String, _ members: CoreMembers) throws {
        func text(_ name: String) -> String? { try? members.read(name) }
        func transaction() throws -> String {
            guard let json = members["tx"] else { throw CoreRefusal.refused }
            return String(decoding: json, as: UTF8.self)
        }
        switch kind {
        case "account": self = .account(address: text("address") ?? "")
        case "code": self = .code(address: text("address") ?? "")
        case "storage": self = .storage(address: text("address") ?? "", slot: text("slot") ?? "")
        case "call_tx": self = .call(transaction: try transaction())
        case "estimate_tx": self = .gas(transaction: try transaction())
        case "fee": self = .fees
        default: throw CoreRefusal.refused
        }
        switch self {
        case .account(""), .code(""), .storage("", _), .storage(_, ""): return nil
        default: break
        }
    }
}

nonisolated private extension CoreJSON {
    /// A light client's answer as the engine takes it: the names of its
    /// members in snake case, and the block it was proven at, which is the
    /// same before and after.
    init?(myotis answer: String) {
        guard let members = try? CoreMembers(Data(answer.utf8)).values else { return nil }
        let payload = members.map { name, value in
            let name = name.replacing(/[A-Z]/) { "_" + $0.output.lowercased() }
            return "\"\(name)\":\(String(decoding: value, as: UTF8.self))"
        }
        let block = members["blockNumber"].map { String(decoding: $0, as: UTF8.self) } ?? "null"
        let json = #"{"payload":{\#(payload.joined(separator: ","))},"block_before":\#(block),"block_after":\#(block)}"#
        self.init(Data(json.utf8))
    }
}

private extension Error {
    /// The call takes more gas than its source allows, however busy that is.
    /// It may repeat the call's data before it says so.
    nonisolated var isAtCapacity: Bool {
        let text = String(describing: self).replacing(/0x[0-9A-Fa-f]{128,}/, with: "0x")
        return text.replacing(/\s+/, with: " ").prefix(500).contains(
            /out of gas|execution (?:gas|resource) limit|exceeds? (?:the )?(?:gas|execution) limit/.ignoresCase()
        )
    }
}

/// A call the light client proved, or one of the engine's words for why
/// not. A revert is an answer too: the engine learns from it that a name has
/// no resolver, or that a gateway must be asked.
nonisolated enum Proven: Encodable, Equatable, Sendable {
    case result(String, block: UInt64?)
    case revert(String)
    case failure(String)

    /// What fits one frame, with room for the rest of the message.
    private static let maxHex = (1 << 20) - 1024

    init(_ outcome: MyotisCallOutcome) {
        let hex: String
        let proven: Self
        switch outcome {
        case .ok(let result, let block): (hex, proven) = (result, .result(result, block: block))
        case .revert(let data): (hex, proven) = (data, .revert(data))
        case .unavailable: self = .failure("unavailable"); return
        case .error: self = .failure("error"); return
        }
        if hex.utf8.count > Self.maxHex {
            self = .failure("too_large")
        } else if !hex.isHexData {
            self = .failure("invalid_argument")
        } else {
            self = proven
        }
    }

    private enum Keys: String, CodingKey { case result_hex, optimistic_block_number, revert, failure }

    func encode(to encoder: Encoder) throws {
        var members = encoder.container(keyedBy: Keys.self)
        switch self {
        case .result(let hex, let block):
            try members.encode(hex, forKey: .result_hex)
            try members.encode(block, forKey: .optimistic_block_number)
        case .revert(let hex): try members.encode(hex, forKey: .revert)
        case .failure(let why): try members.encode(why, forKey: .failure)
        }
    }
}

nonisolated private extension String {
    /// `0x` and whole bytes.
    var isHexData: Bool {
        utf8.count >= 2 && utf8.count % 2 == 0 && hasPrefix("0x") && utf8.dropFirst(2).allSatisfy {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0 | 0x20)
        }
    }
}
