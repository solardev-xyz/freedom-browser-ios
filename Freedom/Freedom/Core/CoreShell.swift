import CoreKit
import Foundation
import MyotisKit

/// The light client, as the engine uses it.
@MainActor
protocol LightClient: AnyObject {
    func isReady(chainId: UInt64) -> Bool
    /// Runs a call on proven state. It can't be cancelled.
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome
}

extension MyotisNode: LightClient {
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome {
        await ethCall(chainId: chainId, to: to, data: data)
    }
}

/// What the engine can't do itself and asks the app for: the network and
/// the light client (freedom-core design 0004, Requests the core makes).
@MainActor
final class CoreShell {
    typealias Gateway = @Sendable (_ url: String, _ post: Data?, _ limit: Int) async throws -> (status: Int, body: Data)

    private let settings: SettingsStore
    private let myotis: any LightClient
    private let http: CoreHTTP
    private let gateway: Gateway
    /// Proven calls running. They can't be cancelled, so each counts until
    /// it ends.
    private var provenCalls = 0
    private static let maxProvenCalls = 8

    init(
        settings: SettingsStore, myotis: any LightClient, http: CoreHTTP = CoreHTTP(),
        gateway: @escaping Gateway = { try await CoreGateway.fetch($0, post: $1, upTo: $2) }
    ) {
        self.settings = settings
        self.myotis = myotis
        self.http = http
        self.gateway = gateway
    }

    func handlers(_ endpoints: CoreEndpoints) -> [String: CoreSession.Handler] {
        [
            "shell.rpc": { [http] request in
                let ask: RPCAsk = try request.params()
                guard endpoints.isCurrent(ask.generations, in: \.ens),
                      let server = endpoints.url(ask.endpoint, for: .names) else {
                    throw CoreRefusal.staleGeneration
                }
                return try await http.rpc(server, ask.body)
            },
            "shell.tezos": { [http] request in
                let ask: TezosAsk = try request.params()
                guard endpoints.isCurrent(ask.generations, in: \.tezos),
                      let server = endpoints.url(ask.endpoint, for: .tezos) else {
                    throw CoreRefusal.staleGeneration
                }
                return try await http.tezos(server, path: ask.path, post: ask.method == "POST" ? ask.body ?? "" : nil)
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
                let ask: ProvenAsk = try request.params()
                guard ask.myotis == "call", let self else { return Proven.failure("invalid_argument") }
                return try await self.prove(ask, for: endpoints)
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
        guard myotis.isReady(chainId: chain), provenCalls < Self.maxProvenCalls else { return .failure("unavailable") }
        provenCalls += 1
        defer { provenCalls -= 1 }
        let outcome = await myotis.prove(chainId: chain, to: ask.to, data: ask.data)
        guard myotis.isReady(chainId: chain) else { return .failure("lifecycle") }
        return Proven(outcome)
    }
}

// MARK: - What it asks and is told

nonisolated private struct RPCAsk: Decodable {
    let endpoint, body: String
    let generations: NamingGenerations?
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
    let myotis: String?
    let to, data: String
    let generations: NamingGenerations?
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
