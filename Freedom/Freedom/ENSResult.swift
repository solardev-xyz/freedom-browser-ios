import CoreKit
import Foundation

enum ENSContentCodec: CaseIterable {
    case bzz
    case ipfs
    case ipns

    /// URL scheme the codec maps to. Used by handlers when building
    /// codec-mismatch error pages and when picking the expected codec
    /// for a given request scheme.
    var scheme: String {
        switch self {
        case .bzz: return "bzz"
        case .ipfs: return "ipfs"
        case .ipns: return "ipns"
        }
    }

    init?(scheme: String) {
        guard let codec = Self.allCases.first(where: { $0.scheme == scheme }) else { return nil }
        self = codec
    }
}

struct ENSResolvedContent {
    let name: String
    let uri: URL
    /// Decoded content reference — the hex swarm reference for `.bzz`,
    /// the CID string (`Qm…` / `bafy…` / etc.) for `.ipfs`/`.ipns`.
    /// Carried alongside `uri` so a scheme handler can route a
    /// name-host URL (`bzz://swarm.eth/`) to the resolved content
    /// without re-parsing the URI.
    let contentRef: String
    let codec: ENSContentCodec
    let trust: ENSTrust
    /// Path embedded in a published website URI (Tezos Domains
    /// `ipfs://<cid>/site`): the scheme handler prepends it to every
    /// request under the name. Empty for ENS contenthashes.
    var basePath: String = ""
}

nonisolated enum ENSNotFoundReason {
    case noResolver
    case noContenthash
    case emptyContenthash
    /// Resolver reverted with EIP-3668 OffchainLookup but the user has
    /// CCIP-Read disabled. Distinct from `.noContenthash` so we don't
    /// silently pin a verified "no content" verdict when the name does
    /// have content that just requires an offchain hop the user opted out of.
    case ccipDisabled
    /// The name has a resolver, but no address for the network.
    case emptyAddress
}

struct ENSConflictGroup: Equatable {
    let resolvedData: Data?
    let reason: ENSNotFoundReason?
    let hosts: [String]
    /// A human-readable answer (a Tezos website record is a URI, not
    /// contenthash bytes); shown instead of `resolvedData` when set.
    var value: String? = nil
}

enum ENSResolutionError: Error {
    case notFound(ENSNotFoundReason)
    case unsupportedCodec(rawBytes: Data, trust: ENSTrust)
    case conflict(groups: [ENSConflictGroup], trust: ENSTrust)
    /// The servers contradict each other about the chain itself: too few
    /// have the same block. A sign of an attack, not of a bad network.
    case anchorDisagreement(largestBucketSize: Int, total: Int, threshold: Int)
    /// A WNS or GNS name was asked for an address on another chain than
    /// Ethereum. Those registries have only that one record, which would be
    /// the wrong chain's address.
    case notSupportedOnChain(system: NameSystem, chainID: Int)
    /// The chain has no ENSIP-11 coin type (ID ≥ 2^31 or non-positive).
    case unsupportedChain(chainID: Int)
    /// No answer, for this reason of freedom-core's.
    case failed(String)
    /// The engine that looks names up has ended.
    case engineEnded(CoreEnd)
}
