import CoreKit
import Foundation

/// What the engine is told about names: which servers and methods to use,
/// and how (freedom-core design 0004, Configuration).
nonisolated struct NamingConfiguration: Encodable, Equatable, Sendable {
    private enum CodingKeys: CodingKey { case rpc, direct, policy, quorum, myotis_enabled, myotis_timeout_ms, tezos }

    struct Endpoint: Encodable, Equatable { let endpoint: String; let provider: Int }
    struct Direct: Encodable, Equatable { let endpoint: String; let user_configured: Bool }
    struct Policy: Encodable, Equatable { let order: [String]; let prefer_verified: Bool }
    struct Quorum: Encodable, Equatable { let k, m, timeout_ms: Int; let anchor: String; let anchor_ttl_ms: Int }

    let rpc: [Endpoint]
    let direct: Direct?
    let policy: Policy
    let quorum: Quorum
    let myotis_enabled: Bool
    /// How long the light client may take in one lookup before the next
    /// method is asked. While it catches up, it can take minutes.
    let myotis_timeout_ms = 5000
    let tezos: [String]
    /// Whether gateways may be asked. The app refuses the engine's requests
    /// itself, but an answer that came through one mustn't outlast the
    /// user's choice.
    let asksGateways: Bool

    /// The engine takes no more.
    static let maxEndpoints = 64

    /// The servers behind its references, by what they are for.
    typealias Servers = [CoreEndpoints.Purpose: [URL]]
}

/// Name lookups through the engine. It is told what has changed before it is
/// asked, and an answer that a change has overtaken is asked for again.
@MainActor
final class CoreNaming {
    /// A lookup the engine couldn't answer.
    nonisolated struct Failure: Error {
        struct Disagreement: Decodable, Equatable, Sendable { let largest, answered, needed: Int }

        let message: String
        /// The servers contradict each other about the chain itself.
        var disagreement: Disagreement?

        static let keptChanging = Failure(message: "the light client or the settings kept changing")
        static let tookTooLong = Failure(message: "it took too long")
    }

    struct Answer<Result: Decodable & Sendable>: Sendable {
        let result: Result
        /// The host of a server the answer names.
        let host: @Sendable (Wire.Server) -> String
    }

    /// What a lookup rests on: an answer from before a change isn't used.
    enum System {
        case ens
        case tezos
    }

    /// Whether the light client can prove a call now, and may.
    nonisolated struct Availability: Encodable, Equatable, Sendable { let ready, enabled: Bool }

    typealias Configure = @MainActor (CoreEndpoints) -> (NamingConfiguration, NamingConfiguration.Servers)

    private let runtime: CoreRuntime
    let configure: Configure
    private let availability: @MainActor () -> Availability

    /// What one run of the engine has been told.
    private final class Told {
        let run: CoreRuntime.Run
        var configuration: NamingConfiguration?
        /// As it was told last, whether that arrived or not.
        var asksGateways: Bool?
        var availability: Availability?
        let telling = CoreTelling()

        init(_ run: CoreRuntime.Run) { self.run = run }
    }

    /// All a caller waits.
    private let deadline: Duration
    private var told: Told?
    /// The engine is to forget what it has learned about names and servers.
    private var owesReset = false

    init(
        runtime: CoreRuntime,
        configure: @escaping Configure,
        availability: @escaping @MainActor () -> Availability,
        deadline: Duration = .seconds(120)
    ) {
        self.runtime = runtime
        self.deadline = deadline
        self.configure = configure
        self.availability = availability
    }

    // MARK: - Telling

    /// Forgets every answer, and which servers have failed.
    func reset() {
        owesReset = true
        tell()
    }

    /// The light client went away or came back, if only for a moment. No
    /// answer from before that counts.
    func lightClientChanged() {
        told?.availability = nil
        tell()
    }

    /// Tells a running engine what has changed. Lookups under way depend on
    /// it; later ones ask for it themselves.
    private func tell() {
        guard let told else { return }
        Task { try? await told.telling.settle { due(for: told) } }
    }

    private func told(for run: CoreRuntime.Run) -> Told {
        if let told, told.run === run { return told }
        let new = Told(run)
        told = new
        return new
    }

    private func due(for told: Told) -> CoreTelling.Word? {
        let (session, endpoints) = (told.run.session, told.run.endpoints)
        let (configuration, servers) = configure(endpoints)
        if configuration != told.configuration || owesReset {
            return { [self] in
                let reset = owesReset || (told.asksGateways ?? configuration.asksGateways) != configuration.asksGateways
                owesReset = false
                told.asksGateways = configuration.asksGateways
                // From here on it isn't sure what the engine knows.
                told.configuration = nil
                for (purpose, urls) in servers { endpoints.allow(urls, for: purpose) }
                do {
                    endpoints.adopt(try await session.request(
                        "naming.configure", ConfigureParams(configuration, reset: reset), as: .shell, deadline: .immediate
                    ))
                    told.configuration = configuration
                } catch {
                    owesReset = owesReset || reset
                    throw error
                }
            }
        }
        let availability = availability()
        guard availability != told.availability else { return nil }
        return {
            // It may change while it is on its way.
            told.availability = availability
            do {
                endpoints.adopt(try await session.request(
                    "naming.availability", availability, as: .shell, deadline: .immediate
                ))
            } catch {
                told.availability = nil
                throw error
            }
        }
    }

    // MARK: - Asking

    /// How often a change may overtake a lookup.
    private static let maxAttempts = 3

    func lookup<Result: Decodable & Sendable>(
        _ method: String, _ subject: some Encodable & Sendable, in system: System
    ) async throws -> Answer<Result> {
        do {
            return try await answer(method, subject, in: system, by: .now + deadline)
        } catch is CoreTimeout {
            throw Failure.tookTooLong
        } catch let error as CoreError {
            // It couldn't be told, or asked.
            throw Failure(message: error.message)
        }
    }

    private func answer<Result: Decodable & Sendable>(
        _ method: String, _ subject: some Encodable & Sendable, in system: System, by end: ContinuousClock.Instant
    ) async throws -> Answer<Result> {
        let run = try await Task { try await runtime.run() }.value(by: end)
        let told = told(for: run)
        var attempts = 0
        while true {
            try await told.telling.settle(by: end) { due(for: told) }
            let left = ContinuousClock.now.duration(to: end)
            guard left > .zero else { throw CoreTimeout() }
            let milliseconds = max(1, Int(left / .milliseconds(1)))
            let params = LookupParams(
                subject: subject, deadline_ms: milliseconds, attempts_used: attempts > 0 ? attempts : nil
            )
            let result: Swift.Result<Result, Failure>
            let basis: Basis?
            do {
                // The engine's clock starts when the request arrives.
                let reply: Reply<Result> = try await Task.value(by: end) {
                    try await run.session.request(method, params, deadline: .session(milliseconds))
                }
                (result, basis) = (.success(reply.result), reply.basis)
            } catch let error as CoreError {
                let details: FailedReply? = error.details()
                result = .failure(Failure(
                    message: details?.message ?? error.message, disagreement: details?.block_disagreement
                ))
                basis = details?.basis
            }
            // A change made meanwhile may have been too late for it.
            try await told.telling.settle(by: end) { due(for: told) }
            try Task.checkCancellation()
            guard ContinuousClock.now < end else { throw CoreTimeout() }
            guard run.endpoints.generations.isNewer(than: basis?.generations(for: system)) else {
                let endpoints = run.endpoints
                return Answer(result: try result.get()) { server in
                    switch server {
                    case .reference(let reference): endpoints.host(reference)
                    case .label(let label): label
                    }
                }
            }
            attempts = max(attempts + 1, basis?.attempts ?? 0)
            guard attempts < Self.maxAttempts else { throw Failure.keptChanging }
        }
    }
}

// MARK: - On the wire

nonisolated private struct ConfigureParams: Encodable, Sendable {
    private enum Keys: CodingKey { case reset }

    let configuration: NamingConfiguration
    let reset: Bool

    init(_ configuration: NamingConfiguration, reset: Bool) {
        self.configuration = configuration
        self.reset = reset
    }

    func encode(to encoder: Encoder) throws {
        try configuration.encode(to: encoder)
        var members = encoder.container(keyedBy: Keys.self)
        try members.encode(reset ? "providers" : "none", forKey: .reset)
    }
}

nonisolated private struct LookupParams<Subject: Encodable & Sendable>: Encodable, Sendable {
    private enum Keys: String, CodingKey { case isPrivate = "private", deadline_ms, attempts_used }

    let subject: Subject
    let deadline_ms: Int
    let attempts_used: Int?

    func encode(to encoder: Encoder) throws {
        try subject.encode(to: encoder)
        var members = encoder.container(keyedBy: Keys.self)
        // No name in the engine's log, whichever tab asks.
        try members.encode(true, forKey: .isPrivate)
        try members.encode(deadline_ms, forKey: .deadline_ms)
        try members.encodeIfPresent(attempts_used, forKey: .attempts_used)
    }
}

/// What the engine knew when it answered, and how often it has started
/// again because of a change.
nonisolated private struct Basis: Decodable, Sendable {
    let generations: NamingGenerations?
    let attempts: Int?

    /// Those an answer about `system` rests on.
    func generations(for system: CoreNaming.System) -> NamingGenerations? {
        generations.map {
            switch system {
            case .ens: .init(ens: $0.ens, lifecycle: $0.lifecycle)
            case .tezos: .init(tezos: $0.tezos)
            }
        }
    }
}

nonisolated private struct Reply<Result: Decodable & Sendable>: Decodable, Sendable {
    private enum Keys: CodingKey { case result }

    let result: Result
    let basis: Basis

    init(from decoder: Decoder) throws {
        result = try decoder.container(keyedBy: Keys.self).decode(Result.self, forKey: .result)
        basis = try Basis(from: decoder)
    }
}

nonisolated private struct FailedReply: Decodable {
    private enum Keys: CodingKey { case message, block_disagreement }

    let message: String?
    let block_disagreement: CoreNaming.Failure.Disagreement?
    let basis: Basis

    init(from decoder: Decoder) throws {
        let members = try decoder.container(keyedBy: Keys.self)
        message = try members.decodeIfPresent(String.self, forKey: .message)
        block_disagreement = try members.decodeIfPresent(CoreNaming.Failure.Disagreement.self, forKey: .block_disagreement)
        basis = try Basis(from: decoder)
    }
}
