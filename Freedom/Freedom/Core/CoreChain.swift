import BigInt
import CoreKit
import Foundation
import OSLog
import web3

private let log = Logger(subsystem: "com.browser.Freedom", category: "ChainData")

/// Chains through the engine (freedom-core design 0005). It is told how each
/// is set up before it is asked, and of a change while it is at work. A read
/// that a change has overtaken is made again once. A transaction is only
/// sent again when asked to.
@MainActor
final class CoreChain: ChainAccess, CoreListener {
    private let runtime: CoreRuntime
    private let setups: Derived<[ChainSetup]>
    private let myotis: any LightClient
    private let deadline: Duration

    /// What one run of the engine has been told.
    private final class Told {
        let run: CoreRuntime.Run
        var setups: [ChainSetup]?
        /// Nil where it isn't sure what the engine knows.
        var ready: [Int: Bool?] = [:]
        let telling = CoreTelling()

        init(_ run: CoreRuntime.Run) { self.run = run }
    }

    private var told: Told?

    init(
        runtime: CoreRuntime, setups: Derived<[ChainSetup]>, myotis: any LightClient,
        deadline: Duration = .seconds(120)
    ) {
        self.runtime = runtime
        self.setups = setups
        self.myotis = myotis
        self.deadline = deadline
        // A read under way mustn't go on to a server that was just taken out.
        setups.onChange = { [weak self] in
            Task { [weak self] in
                guard let self, let told else { return }
                try? await told.telling.settle { self.due(for: told) }
            }
        }
        runtime.add(self)
    }

    /// It follows the payments from there on, without being asked.
    func began(_: CoreRuntime.Run) { Task { try? await settle() } }
    func heard(_: CoreEvent) {}
    func ended(_: CoreEnd) {}

    // MARK: - Telling

    private func told(for run: CoreRuntime.Run) -> Told {
        if let told, told.run === run { return told }
        let new = Told(run)
        told = new
        return new
    }

    private func due(for told: Told) -> CoreTelling.Word? {
        let (session, endpoints) = (told.run.session, told.run.endpoints)
        let setups = setups()
        if setups != told.setups {
            return {
                let configuration = ChainConfiguration(setups, endpoints)
                // From here on it isn't sure what the engine knows.
                told.setups = nil
                endpoints.allowForChains(configuration.servers)
                let known: Configured = try await session.request(
                    "chain.configure", configuration, as: .shell, deadline: .immediate
                )
                endpoints.adopt(chains: known.generations)
                told.setups = setups
            }
        }
        for setup in setups {
            let ready = setup.hasLightClient && myotis.isReady(chainId: UInt64(setup.id))
            guard ready != told.ready[setup.id, default: false] else { continue }
            return {
                // It may change while it is on its way.
                told.ready[setup.id] = ready
                do {
                    let _: CoreSession.Nothing = try await session.request(
                        "chain.availability", Availability(chain_id: setup.id, ready: ready), as: .shell,
                        deadline: .immediate
                    )
                } catch {
                    told.ready[setup.id] = .some(nil)
                    throw error
                }
            }
        }
        return nil
    }

    /// Has the engine know how the chains are set up before it goes to one by
    /// itself, for a page or a payment.
    func settle() async throws {
        let told = told(for: try await runtime.run())
        try await told.telling.settle(by: .now + deadline) { due(for: told) }
    }

    // MARK: - Asking

    func read(_ ask: ChainAsk) async throws -> ChainAnswer {
        let (reply, _) = try await reply(to: "chain.request", ReadParams(ask), ask.chainID, within: deadline)
        guard let source = try? ChainSource(rawValue: reply.read("source")) else { throw ChainFailure.unreadable }
        let isVerified = (try? reply.read("verified")) ?? false
        // A server that answers without a result has said nothing: null.
        return ChainAnswer(json: reply["result"] ?? Data("null".utf8), source: source, isVerified: isVerified)
    }

    /// What the engine takes for the base fee can be a server's gas price less
    /// its tip, and so as wrong as that price. The latest block has the one
    /// that counts.
    func fees(chainID: Int) async throws -> ChainFees {
        let latest = ReadParams(ChainAsk(chainID: chainID, method: "eth_getBlockByNumber", params: ["latest", false]))
        for _ in 0..<2 {
            async let answer = try? reply(to: "chain.request", latest, chainID, within: deadline).0
            let (quote, endpoints) = try await reply(
                to: "chain.fee_quote", ChainParams(chain_id: chainID), chainID, within: deadline
            )
            func amount(_ name: String) -> BigUInt? { (try? quote.read(name) as String).flatMap { BigUInt($0) } }
            func generation(_ reply: CoreMembers) -> Int? { try? reply.read("generation") }
            guard let price = amount("effectiveGasPrice") else { throw ChainFailure.unreadable }
            let block = await answer
            // A price and a block from different settings are no pair, and
            // waiting for the block may have taken long.
            if let block, generation(block) != generation(quote) { continue }
            guard let told, told.run.endpoints === endpoints else { continue }
            try await told.telling.settle(by: .now + deadline) { due(for: told) }
            guard endpoints.isCurrent(generation(quote) ?? 0, ofChain: chainID) else { continue }
            let baseFee = (try? block?.read("result", as: FeeBlock.self))?.baseFeePerGas.flatMap(Hex.bigUInt)
            return ChainFees(gasPrice: price, baseFee: baseFee ?? amount("baseFee"))
        }
        throw ChainFailure.unsettled
    }

    /// What a payment should pay for gas now, as the engine works it out.
    func quote(chainID: Int) async throws -> GasFees {
        let (quote, _) = try await reply(to: "chain.fee_quote", ChainParams(chain_id: chainID), chainID, within: deadline)
        func amount(_ name: String) throws -> BigUInt {
            guard let text: String = try? quote.read(name), let amount = BigUInt(text), amount > 0 else {
                throw ChainFailure.unreadable
            }
            return amount
        }
        if (try? quote.read("type")) == "legacy" { return .legacy(price: try amount("gasPrice")) }
        return .dynamic(maximum: try amount("maxFeePerGas"), tip: try amount("maxPriorityFeePerGas"))
    }

    /// Has the engine look up what is usual now, by which it judges the fee
    /// of the next payment. Without that it says it can't.
    func lookUpUsualFee(chainID: Int) async {
        _ = try? await reply(to: "chain.fee_reference", ChainParams(chain_id: chainID), chainID, within: .seconds(10))
    }

    func document(of app: OnchainAppRef) async throws -> ChainDocument {
        let params = DocumentParams(chain_id: app.chainID, contract: app.address, origin: app.permissionKey)
        let (reply, endpoints) = try await reply(
            to: "chain.html", params, app.chainID, within: .seconds(OnchainAppRef.requestTimeout)
        )
        guard let bytes = try? reply.read("html_base64", as: Data.self),
              let html = String(validating: bytes, as: UTF8.self),
              let hash = try? reply.read("hash", as: String.self),
              let standing = try? reply.read("class", as: ChainDocument.Standing.self),
              let trust = try? reply.read("trust", as: Wire.Trust.self) else { throw ChainFailure.unreadable }
        return ChainDocument(html: html, hash: hash, standing: standing, trust: ENSTrust(trust, host: endpoints.host))
    }

    /// What it has begun it ends, whoever still waits: the wallet has to
    /// know what became of a transaction.
    func send(_ transaction: String, chainID: Int) async throws -> SentTransaction {
        try await send(transaction, chainID, without: nil)
    }

    func sendAgain(_ transaction: String, chainID: Int) async throws -> SentTransaction {
        let policy = setups().first { $0.id == chainID }?.policy
        let hasServers = policy?.broadcastOrder.contains(.direct) ?? false
        return try await send(transaction, chainID, without: hasServers ? [.myotis] : nil)
    }

    private func send(_ transaction: String, _ chainID: Int, without excluded: [ChainSource]?) async throws -> SentTransaction {
        guard let bytes = transaction.web3.hexData, !bytes.isEmpty else {
            throw ChainFailure(message: "Not a transaction", code: -32602)
        }
        let hash = bytes.web3.keccak256.web3.hexString
        try Task.checkCancellation()
        return try await Task { try await broadcast(transaction, hash, chainID, excluded) }.value
    }

    private func broadcast(
        _ transaction: String, _ hash: String, _ chain: Int, _ excluded: [ChainSource]?
    ) async throws -> SentTransaction {
        let end = ContinuousClock.now + deadline
        do {
            let run = try await Task { try await runtime.run() }.value(by: end)
            let told = told(for: run)
            try await told.telling.settle(by: end) { due(for: told) }
            let left = Int(ContinuousClock.now.duration(to: end) / .milliseconds(1))
            guard left > 0 else { throw CoreTimeout() }
            let isCertain: Bool
            do {
                let sent: Sent = try await run.session.request(
                    "chain.broadcast",
                    Timed(params: SendParams(chain_id: chain, raw: transaction, exclude_sources: excluded), deadline_ms: left),
                    as: .shell, deadline: .session(left)
                )
                isCertain = sent.outcome == "sent"
                log.info("[chain-data] \(sent.outcome, privacy: .public) on chain \(chain) via \(sent.source, privacy: .public)")
            } catch let error where !(error is CoreError) {
                // The engine didn't get to say.
                isCertain = false
                log.error("[chain-data] nobody knows what became of a transaction on chain \(chain): \(String(describing: error))")
            }
            return SentTransaction(hash: hash, isCertain: isCertain)
        } catch {
            let failure = ChainFailure(error)
            log.info("[chain-data] not sent on chain \(chain): \(failure.message)")
            throw failure
        }
    }

    private func reply(
        to method: String, _ params: some Encodable & Sendable, _ chain: Int, within time: Duration
    ) async throws -> (CoreMembers, CoreEndpoints) {
        do {
            return try await fenced(method, params, chain, by: .now + time)
        } catch {
            guard !(error is CancellationError) else { throw error }
            let failure = ChainFailure(error)
            log.info("[chain-data] \(method, privacy: .public) on chain \(chain) failed: \(failure.message)")
            throw failure
        }
    }

    private func fenced(
        _ method: String, _ params: some Encodable & Sendable, _ chain: Int, by end: ContinuousClock.Instant
    ) async throws -> (CoreMembers, CoreEndpoints) {
        let run = try await Task { try await runtime.run() }.value(by: end)
        let told = told(for: run)
        let endpoints = run.endpoints
        var wasOvertaken = false
        while true {
            try await told.telling.settle(by: end) { due(for: told) }
            let left = Int(ContinuousClock.now.duration(to: end) / .milliseconds(1))
            guard left > 0 else { throw CoreTimeout() }
            let answer: Result<CoreMembers, CoreError>
            let generation: Int?
            do {
                let members = try await Task.value(by: end) { [session = run.session] in
                    try await session.members(method, Timed(params: params, deadline_ms: left), deadline: .session(left))
                }
                (answer, generation) = (.success(members), try? members.read("generation"))
            } catch let error as CoreError {
                answer = .failure(error)
                generation = error.details(FailedReply.self)?.generation
                // It was refused before it was looked at.
                guard generation != nil else { throw error }
            }
            // A change made meanwhile may have been too late for it.
            try await told.telling.settle(by: end) { due(for: told) }
            guard endpoints.generation(ofChain: chain) != nil else { throw ChainFailure(message: "There is no such chain") }
            var isOvertaken = !endpoints.isCurrent(generation ?? 0, ofChain: chain)
            if case .failure(let error) = answer, error.code == "reconfigured" { isOvertaken = true }
            guard isOvertaken else { return (try answer.get(), endpoints) }
            guard !wasOvertaken else { throw ChainFailure.unsettled }
            wasOvertaken = true
        }
    }
}

// MARK: - On the wire

nonisolated private struct ChainConfiguration: Encodable, Sendable {
    private enum CodingKeys: CodingKey { case chains }

    struct Quorum: Encodable { let k, m, timeout_ms: Int }
    struct Server: Encodable { let endpoint: String; let user_configured: Bool; let provider: Int }
    struct Prover: Encodable { let endpoint: String; let zk: Bool }

    struct Chain: Encodable {
        private enum CodingKeys: CodingKey {
            case chain_id, display_name, read_order, broadcast_order, quorum, rpc, prover, myotis
        }

        let chain_id: Int
        let display_name: String
        let read_order, broadcast_order: [ChainSource]
        let quorum: Quorum
        let rpc: [Server]
        let prover: Prover?
        let myotis: Bool

        func encode(to encoder: Encoder) throws {
            var members = encoder.container(keyedBy: CodingKeys.self)
            try members.encode(chain_id, forKey: .chain_id)
            try members.encode(display_name, forKey: .display_name)
            try members.encode(read_order, forKey: .read_order)
            try members.encode(broadcast_order, forKey: .broadcast_order)
            try members.encode(quorum, forKey: .quorum)
            try members.encode(rpc, forKey: .rpc)
            // Null, where there is none: the engine wants to be told.
            try members.encode(prover, forKey: .prover)
            try members.encode(myotis, forKey: .myotis)
        }
    }

    let chains: [Chain]
    /// The servers behind its references.
    let servers: [CoreEndpoints.Server]

    init(_ setups: [ChainSetup], _ endpoints: CoreEndpoints) {
        var servers: [CoreEndpoints.Server] = []
        func reference(_ url: URL, _ purpose: CoreEndpoints.Server.Purpose) -> String {
            let server = CoreEndpoints.Server(url: url, purpose: purpose)
            servers.append(server)
            return endpoints.reference(to: server)
        }
        chains = setups.map { setup in
            Chain(
                chain_id: setup.id, display_name: setup.name,
                read_order: setup.policy.readOrder, broadcast_order: setup.policy.broadcastOrder,
                quorum: .init(k: setup.policy.quorumK, m: setup.policy.quorumM, timeout_ms: setup.policy.quorumTimeoutMs),
                rpc: zip(setup.servers, CoreEndpoints.providers(of: setup.servers.map(\.url))).map {
                    .init(endpoint: reference($0.url, .chain(setup.id)), user_configured: $0.isUsersOwn, provider: $1)
                },
                prover: setup.prover.map {
                    .init(endpoint: reference($0, .prover(setup.id)), zk: setup.policy.zkProof)
                },
                myotis: setup.hasLightClient
            )
        }
        self.servers = servers
    }
}

nonisolated private struct Configured: Decodable, Sendable {
    let generations: [Int: Int]
}

nonisolated private struct Availability: Encodable, Sendable {
    let chain_id: Int
    let ready: Bool
}

nonisolated private struct ChainParams: Encodable, Sendable { let chain_id: Int }

nonisolated private struct SendParams: Encodable, Sendable {
    let chain_id: Int
    let raw: String
    let exclude_sources: [ChainSource]?
}

/// `sent`, or `uncertain`. Anything else is an error.
nonisolated private struct Sent: Decodable, Sendable { let source, outcome: String }

nonisolated private struct FeeBlock: Decodable, Sendable { let baseFeePerGas: String? }

nonisolated private struct DocumentParams: Encodable, Sendable {
    let chain_id: Int
    let contract, origin: String
}

nonisolated private struct ReadParams: Encodable, Sendable {
    let chain_id: Int
    let method: String
    let params: [JSONValue]
    let include_trust = false
    let origin: String?
    let background: Bool
    let profile: String
    let exclude_sources: [ChainSource]

    init(_ ask: ChainAsk) {
        chain_id = ask.chainID
        method = ask.method
        params = ask.params
        origin = ask.page
        background = ask.isBackground
        profile = ask.isSwarmLogScan ? "ant_scan" : "default"
        exclude_sources = ask.excluded
    }
}

/// Params with the time that is left for them.
nonisolated private struct Timed<Params: Encodable & Sendable>: Encodable, Sendable {
    private enum Keys: CodingKey { case deadline_ms }

    let params: Params
    let deadline_ms: Int

    func encode(to encoder: Encoder) throws {
        try params.encode(to: encoder)
        var members = encoder.container(keyedBy: Keys.self)
        try members.encode(deadline_ms, forKey: .deadline_ms)
    }
}

nonisolated private struct FailedReply: Decodable, Sendable {
    let kind: String?
    let generation: Int?
    let message: String?
    let props: [String: JSONValue]?
    /// What became of a transaction that wasn't sent.
    let outcome: String?
}

nonisolated private extension ChainFailure {
    /// What freedom-core says of an `html()` answer it can't decode
    /// (fc-dweb's `HtmlError`).
    static let noPage: Set = [
        "html() returned malformed ABI data", "invalid BytesLike value", "invalid length for result data",
        "could not decode result data", "deferred error during ABI decoding triggered accessing index 0",
    ]

    init(_ error: any Error) {
        switch error {
        case let failure as ChainFailure: self = failure
        case is CoreTimeout: self.init(message: "The chain request took too long", isTimeout: true)
        case let error as CoreError:
            let details = error.details(FailedReply.self)
            func prop(_ name: String) -> JSONValue? { details?.props?[name] }
            var code: Int?
            if case .number(let number)? = prop("code") { code = Int(exactly: number) }
            let data = prop("data")
            self.init(
                message: details?.message ?? error.message, code: code, data: data == .null ? nil : data,
                isTimeout: error.code == "deadline" || prop("failureKind") == "timeout",
                wasRefused: details?.outcome == "rejected",
                isTooLarge: prop("code") == "ONCHAIN_APP_TOO_LARGE",
                isNoPage: details?.kind == "core" && Self.noPage.contains(details?.message ?? "")
            )
        default: self.init(message: "Chain data is unavailable")
        }
    }
}
