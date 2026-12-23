import Foundation

nonisolated enum ENSTrustLevel {
    case verified
    case userConfigured
    case unverified
    case conflict

    var displayName: String {
        switch self {
        case .verified: "Verified"
        case .userConfigured: "User-configured"
        case .unverified: "Unverified"
        case .conflict: "Conflict"
        }
    }
}

/// How an answer was reached, for a name or for chain data. Several of these
/// can be `verified` and still ask for different trust, so the trust sheet
/// says which it was: this device's own light client, a proof from a remote
/// prover, or several servers that agree.
enum ENSResolutionMethod: String {
    case myotis
    /// Chain data only. Its proofs don't cover the contract code a name
    /// lookup runs.
    case colibri
    case quorum
    case userConfigured = "user-configured"
    /// One server's word.
    case direct

    var displayName: String {
        switch self {
        case .myotis: "P2P Light Client"
        case .colibri: "Colibri"
        case .quorum: "Quorum"
        case .userConfigured: "Custom RPC"
        case .direct: "Direct RPC"
        }
    }
}

/// The ways a name can be looked up, in an order the user chooses.
enum NameMethod: String, CaseIterable, Sendable {
    case myotis
    case quorum
    /// The user's own server where they entered one, else the first public
    /// one. (Its saved name is older than the second meaning.)
    case direct = "user-configured"
}

struct ENSBlock: Hashable {
    let number: UInt64
    let hash: String
}

struct ENSTrust: Equatable {
    let level: ENSTrustLevel
    /// Which naming system produced this result (ENS vs the NameNFT-backed
    /// WNS/GNS). Defaulted so pre-.wei construction sites stay valid; the
    /// UI uses it to label trust with the right system name.
    var system: NameSystem = .ens
    let method: ENSResolutionMethod
    /// The block it was read at. Nil when there was no single one.
    let block: ENSBlock?
    let agreed: [String]
    let dissented: [String]
    /// Every server asked, where the answer says.
    let queried: [String]
    /// How many servers were to be asked, and how many had to agree. For a
    /// Tezos name, how many answered and how many of those agree.
    let k: Int
    let m: Int
}

/// A name shown with an address, and what connects the two.
enum AddressName: Equatable, Sendable {
    case none
    /// The address goes by this name, and the name leads back to it.
    case primary(String, ENSTrustLevel)
    /// The user entered this name, and it leads to the address. The address
    /// may go by another.
    case entered(String, ENSTrustLevel)
    /// The address claims a name that doesn't lead back to it. Nil when the
    /// name itself could mislead.
    case claimed(String?)
}
