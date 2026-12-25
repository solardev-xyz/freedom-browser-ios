import Foundation
import web3

/// The engine's answers about names, as it writes them (freedom-core design
/// 0004, Replies), and how sure it is of any answer.
nonisolated enum Wire {
    /// A server in an answer: one the app configured, by its reference, or a
    /// plain label (`myotis-p2p`).
    enum Server: Decodable, Sendable, Equatable {
        case reference(String)
        case label(String)

        private enum Keys: CodingKey { case ref }

        init(from decoder: Decoder) throws {
            if let members = try? decoder.container(keyedBy: Keys.self) {
                self = .reference(try members.decode(String.self, forKey: .ref))
            } else {
                self = .label(try decoder.singleValueContainer().decode(String.self))
            }
        }
    }

    /// `{ number, hash }`, a number alone, or null.
    struct Block: Decodable, Sendable {
        let block: ENSBlock

        private enum Keys: CodingKey { case number, hash }

        init(from decoder: Decoder) throws {
            if let members = try? decoder.container(keyedBy: Keys.self) {
                block = ENSBlock(
                    number: try members.decode(UInt64.self, forKey: .number),
                    hash: try members.decode(String.self, forKey: .hash)
                )
            } else {
                block = ENSBlock(number: try decoder.singleValueContainer().decode(UInt64.self), hash: "")
            }
        }
    }

    struct Trust: Decodable, Sendable {
        struct Quorum: Decodable, Sendable { let k, m: Int }

        let level: String
        /// Names only.
        let system: String?
        let method: String?
        let block: Block?
        let agreed, dissented, queried: [Server]?
        let quorum: Quorum?
        // A Tezos answer has them here.
        let k, m: Int?
    }

    struct Group: Decodable, Sendable {
        let resolvedData: String?
        let reason: String?
        let value: String?
        let urls: [Server]
    }

    struct Content: Decodable, Sendable {
        let type: String
        /// The name as it is looked up: in lower case, its letters in the
        /// form ENS allows.
        let name: String?
        let reason: String?
        let error: String?
        let `protocol`: String?
        let uri: String?
        let decoded: String?
        let contentHash: String?
        let trust: Trust?
        let groups: [Group]?
        // Tezos only.
        let basePath: String?
    }

    struct Address: Decodable, Sendable {
        let success: Bool
        let system: String?
        let address: String?
        let record: String?
        let reason: String?
        let error: String?
        let trust: Trust?
        let groups: [Group]?
    }

    struct Reverse: Decodable, Sendable {
        let success: Bool
        let name: String?
        let claimedName: String?
        let reason: String?
        let error: String?
        let unverifiedCause: String?
        let trust: Trust?
    }
}

nonisolated extension ENSTrustLevel {
    init(_ trust: Wire.Trust) {
        self = switch trust.level {
        case "verified": .verified
        case "user-configured": .userConfigured
        case "conflict": .conflict
        // Whatever a newer engine may call it, it isn't known to be sure.
        default: .unverified
        }
    }
}

nonisolated extension ENSTrust {
    init(_ trust: Wire.Trust, host: (Wire.Server) -> String) {
        let level = ENSTrustLevel(trust)
        let k = trust.quorum?.k ?? trust.k ?? 1
        let method: ENSResolutionMethod = switch trust.method {
        case "myotis": .myotis
        case "colibri": .colibri
        case _ where level == .userConfigured: .userConfigured
        // Chain data from one server, after too few agreed.
        case "direct": .direct
        default: k > 1 ? .quorum : .direct
        }
        self.init(
            level: level,
            system: trust.system.flatMap(NameSystem.init(rawValue:)) ?? .ens,
            method: method,
            block: trust.block?.block,
            agreed: (trust.agreed ?? []).map(host),
            dissented: (trust.dissented ?? []).map(host),
            queried: (trust.queried ?? []).map(host),
            k: k,
            m: trust.quorum?.m ?? trust.m ?? 1
        )
    }
}

nonisolated extension ENSConflictGroup {
    init(_ group: Wire.Group, host: (Wire.Server) -> String) {
        self.init(
            resolvedData: group.resolvedData?.web3.hexData,
            reason: group.reason.flatMap(ENSNotFoundReason.init(wire:)),
            hosts: group.urls.map(host),
            value: group.value ?? group.reason.flatMap { ENSNotFoundReason(wire: $0) == nil ? $0 : nil }
        )
    }
}

nonisolated extension ENSNotFoundReason {
    init?(wire reason: String) {
        switch reason {
        case "NO_RESOLVER": self = .noResolver
        case "NO_CONTENTHASH": self = .noContenthash
        case "EMPTY_CONTENTHASH": self = .emptyContenthash
        case "NO_ADDRESS": self = .emptyAddress
        default: return nil
        }
    }
}
