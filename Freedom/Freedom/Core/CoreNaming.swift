import CoreKit
import Foundation

/// What the engine is told about names: which servers and methods to use,
/// and how (freedom-core design 0004, Configuration).
nonisolated struct NamingConfiguration: Encodable, Equatable, Sendable {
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
    private let configure: Configure
    private let availability: @MainActor () -> Availability

    /// What one run of the engine has been told.
    private final class Told {
        let run: CoreRuntime.Run
        var configuration: NamingConfiguration?
        var availability: Availability?
        var generations = Generations()
        /// The word it is being given. One goes at a time.
        var telling: Task<Void, Error>?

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
        Task { try? await settle(told) }
    }

    private func told(for run: CoreRuntime.Run) -> Told {
        if let told, told.run === run { return told }
        let new = Told(run)
        told = new
        return new
    }

    /// Returns once the engine knows everything as it is now.
    private func settle(_ told: Told) async throws {
        while true {
            if let telling = told.telling {
                try await telling.value
                continue
            }
            guard let next = due(for: told) else { return }
            told.telling = Task {
                defer { told.telling = nil }
                try await next()
            }
        }
    }

    private func due(for told: Told) -> (@MainActor () async throws -> Void)? {
        let session = told.run.session
        let (configuration, servers) = configure(told.run.endpoints)
        if configuration != told.configuration || owesReset {
            return { [self] in
                let reset = owesReset
                owesReset = false
                for (purpose, urls) in servers { told.run.endpoints.allow(urls, for: purpose) }
                do {
                    let generations: Generations = try await session.request(
                        "naming.configure", ConfigureParams(configuration, reset: reset), as: .shell, deadline: .immediate
                    )
                    told.generations.adopt(generations)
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
                let generations: Generations = try await session.request(
                    "naming.availability", availability, as: .shell, deadline: .immediate
                )
                told.generations.adopt(generations)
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
        let start = ContinuousClock.now
        let run = try await runtime.run()
        let told = told(for: run)
        var attempts = 0
        while true {
            try await settle(told)
            let left = deadline - (ContinuousClock.now - start)
            guard left > .zero else { throw Failure(message: "it took too long") }
            let milliseconds = max(1, Int(left / .milliseconds(1)))
            let params = LookupParams(
                subject: subject, deadline_ms: milliseconds, attempts_used: attempts > 0 ? attempts : nil
            )
            let result: Swift.Result<Result, Failure>
            let basis: Basis?
            do {
                let reply: Reply<Result> = try await run.session.request(method, params, deadline: .session(milliseconds))
                (result, basis) = (.success(reply.result), reply.basis)
            } catch let error as CoreError {
                let details: FailedReply? = error.details()
                result = .failure(Failure(
                    message: details?.message ?? error.message, disagreement: details?.block_disagreement
                ))
                basis = details?.basis
            }
            // A change made meanwhile may have been too late for it.
            try await settle(told)
            guard told.generations.isNewer(than: basis?.generations, in: system) else {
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

/// Counters the engine raises with every change it is told.
nonisolated private struct Generations: Decodable, Sendable {
    var ens: Int?
    var tezos: Int?
    var lifecycle: Int?

    mutating func adopt(_ newer: Generations) {
        ens = [ens, newer.ens].compactMap(\.self).max()
        tezos = [tezos, newer.tezos].compactMap(\.self).max()
        lifecycle = [lifecycle, newer.lifecycle].compactMap(\.self).max()
    }

    func isNewer(than other: Generations?, in system: CoreNaming.System) -> Bool {
        func isNewer(_ part: KeyPath<Generations, Int?>) -> Bool {
            guard let mine = self[keyPath: part], let theirs = other?[keyPath: part] else { return false }
            return mine > theirs
        }
        return switch system {
        case .ens: isNewer(\.ens) || isNewer(\.lifecycle)
        case .tezos: isNewer(\.tezos)
        }
    }
}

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
    let generations: Generations?
    let attempts: Int?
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
