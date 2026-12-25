import Foundation

/// The systems a name can belong to. ENS and Tezos Domains have registries
/// of their own; WNS (`.wei`, z0r0z/wei-names) and GNS (`.gwei`,
/// lucadonnoh/gwei-names) keep their records in NameNFT contracts on
/// Ethereum. freedom-core looks all of them up.
enum NameSystem: String, Equatable, Sendable, CaseIterable {
    case ens
    case wns
    case gns
    case tezos

    var label: String {
        switch self {
        case .ens: "ENS"
        case .wns: "WNS"
        case .gns: "GNS"
        case .tezos: "Tezos Domains"
        }
    }

    /// Which system resolves `name`. `.box` intentionally maps to `.ens`
    /// — 3DNS `.box` names live in the ENS registry.
    static func forName(_ name: String) -> NameSystem {
        let lower = name.lowercased()
        if lower.hasSuffix(".wei") { return .wns }
        if lower.hasSuffix(".gwei") { return .gns }
        return .ens
    }

    /// Desktop's `isEnsHost` — true when `host` ends with a supported
    /// Ethereum-name suffix in any system (.eth/.box ENS, .wei WNS,
    /// .gwei GNS). Used for permission keying and wallet-recipient
    /// shape checks.
    static func isSupportedName(_ host: some StringProtocol) -> Bool {
        let lower = host.lowercased()
        return lower.hasSuffix(".eth") || lower.hasSuffix(".box")
            || lower.hasSuffix(".wei") || lower.hasSuffix(".gwei")
    }

    /// Desktop's `isDwebNameHost`: an Ethereum name or a Tezos Domains
    /// name — hosts that key permissions by name and that a published
    /// website record must never point back at.
    static func isDwebName(_ host: some StringProtocol) -> Bool {
        isSupportedName(host) || TezosDomains.isName(host)
    }

    /// Suffixes the browser routes through name resolution (address bar,
    /// URL classification). `.box` is deliberately absent: it's also a
    /// real DNS TLD and iOS has always loaded it over https — changing
    /// that is a separate decision from adding .wei/.gwei, which have no
    /// DNS equivalent.
    static let navigableSuffixes: [String] = [".eth", ".wei", ".gwei"]

    /// ENSv2 candidate detection (desktop `isPotentialEnsName`, per the
    /// ENS readiness guide): any dot-separated string may be an ENS
    /// name — `.eth`, a DNS-imported name (`gregskril.com`), a
    /// subdomain, an emoji or IDN label. Shape check only; ENSIP-15
    /// normalization runs in freedom-core. Used where the user *asked*
    /// for a name (wallet recipient, explicit `ens://` or content-scheme
    /// host), never to reroute a bare DNS name typed into the address
    /// bar away from HTTPS.
    static func isPotentialEnsName(_ value: some StringProtocol) -> Bool {
        guard value.contains(".") else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v < 32 || v == 127 { return false }
            if " \t\n\r/:@?#%\\".unicodeScalars.contains(scalar) { return false }
        }
        return value.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty }
    }

    /// Hosts that mean "a public/loopback IPFS gateway URL pasted in
    /// gateway form" (`ipfs://ipfs.io/ipfs/<cid>`, Kubo dir-listing
    /// links as `ipfs://localhost:8080/ipfs/<cid>`), which the IPFS
    /// handler serves by its embedded reference. A gateway hostname is
    /// a well-formed DNS name, so name detection must decline these or
    /// the CID never loads (desktop `KNOWN_GATEWAY_HOSTS`).
    static func isKnownIpfsGatewayHost(_ host: some StringProtocol) -> Bool {
        let lower = host.lowercased()
        if knownIpfsGatewayHosts.contains(lower) { return true }
        return lower.hasSuffix(".localhost")
    }

    private static let knownIpfsGatewayHosts: Set<String> = [
        "localhost", "127.0.0.1", "0.0.0.0", "[::1]", "::1",
        "dweb.link", "ipfs.io", "gateway.ipfs.io",
        "cf-ipfs.com", "cloudflare-ipfs.com",
        "gateway.pinata.cloud", "nftstorage.link", "w3s.link",
        "4everland.io", "trustless-gateway.link",
    ]
}
