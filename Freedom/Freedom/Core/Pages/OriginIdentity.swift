import CoreKit
import Foundation

/// Which site a page is of. Its permissions are kept under `key`.
nonisolated struct OriginIdentity: Hashable, Sendable {
    enum Scheme: String, Sendable {
        case ens, bzz, ipfs, ipns, rad, https, http, other
        /// Tezos Domains name (`name.tez`), keyed bare like `.ens`.
        case tez
        /// Contract-hosted app (ERC-8244), keyed `web3://<addr>[:<chainId>]`.
        case web3
    }

    let key: String
    let scheme: Scheme

    init(key: String, scheme: Scheme) { (self.key, self.scheme) = (key, scheme) }

    /// Of the page the user sees under this address. The engine says what
    /// its permissions are kept under; nil for a page that can't be told
    /// from others.
    init?(page address: URL) {
        guard let key = CorePageKey.key(of: address.absoluteString) else { return nil }
        let scheme = key.range(of: "://").map { Scheme(rawValue: String(key[..<$0.lowerBound])) ?? .other }
        self.init(key: key, scheme: scheme ?? (TezosDomains.isName(key) ? .tez : .ens))
    }

    /// A plain-http page off this device: anyone on the network path can
    /// rewrite it, and with it use whatever the user granted it.
    var isUnencryptedRemote: Bool {
        guard scheme == .http else { return false }
        return !["127.0.0.1", "localhost", "::1"].contains(URL(string: key)?.host?.lowercased())
    }

    /// Names are kept bare, but users expect to see `ens://foo.eth`.
    var displayString: String {
        switch scheme {
        case .ens: "ens://\(key)"
        case .tez: "tez://\(key)"
        default: key
        }
    }

    /// Human label for approval-sheet scheme subtitles.
    var schemeDisplayLabel: String {
        switch scheme {
        case .ens: "via Swarm (ENS name)"
        case .tez: "Tezos Domains name"
        case .bzz: "Swarm content-address"
        case .https: "Web over HTTPS"
        case .http: "Web over HTTP"
        case .ipfs: "IPFS content-address"
        case .ipns: "IPNS name"
        case .rad: "Radicle"
        case .web3: "Onchain app (contract-hosted)"
        case .other: "Unknown origin"
        }
    }
}
