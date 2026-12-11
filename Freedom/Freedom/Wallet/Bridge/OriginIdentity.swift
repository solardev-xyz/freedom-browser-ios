import Foundation

/// Byte-identical to desktop's `getPermissionKey` in
/// `src/shared/origin-utils.js` — same mnemonic → same permission keys
/// across iOS and desktop.
struct OriginIdentity: Equatable, Hashable, Sendable {
    enum Scheme: String, Sendable {
        case ens, bzz, ipfs, ipns, rad, https, http, other
        /// Tezos Domains name (`name.tez`), keyed bare like `.ens`.
        case tez
        /// Contract-hosted app (ERC-8244), keyed `web3://<addr>[:<chainId>]`.
        case web3
        /// A remote browser connected over an openlv session (QR scan /
        /// pasted link). Constructed directly by `OpenLVWalletSession`
        /// for its approval sheets — never parsed from a tab URL and
        /// never persisted to a permission store.
        case openlv
    }

    let key: String
    let scheme: Scheme

    /// Which origins reach `RPCRouter` (§6.5). Dweb cousins (ipfs/ipns/rad)
    /// and plaintext http are refused for parity with desktop. ENS-named
    /// hosts never carry these schemes: `from(string:)` carves
    /// `ipfs://name.eth` out to `.ens` before scheme classification, same
    /// as desktop's name-host carve-out.
    var isEligibleForWallet: Bool {
        switch scheme {
        case .https, .ens, .bzz, .web3, .tez: return true
        case .http:
            #if DEBUG
            // Dev harnesses (swarm-kit test centers, wallet test pages)
            // serve over plain http on loopback. Release builds keep the
            // plaintext-http refusal; a loopback origin can't be spoofed
            // by a remote site, so this widens nothing in production.
            return isLoopbackHost
            #else
            return false
            #endif
        // .openlv never arrives via a tab — its requests bypass the
        // dapp bridge entirely, so tab-side eligibility stays false.
        case .ipfs, .ipns, .rad, .other, .openlv: return false
        }
    }

    /// Which origins `window.swarm` serves. Wider than the wallet: the
    /// SWIP keys every one of these (§"Origin Normalization" lists ipfs,
    /// ipns and rad roots), and desktop gates no scheme. A grant is still
    /// per origin, so an IPFS or plain-http page gets only what the user
    /// grants that page. Refused: pages without a stable key (`.other`:
    /// data:, about:, internal pages) and `.openlv`, which never comes
    /// from a tab.
    var isEligibleForSwarm: Bool {
        switch scheme {
        case .https, .http, .ens, .bzz, .ipfs, .ipns, .rad, .web3, .tez: return true
        case .other, .openlv: return false
        }
    }

    /// A plain-http page off this device: anyone on the network path can
    /// rewrite it, and with it use whatever the user granted it.
    var isUnencryptedRemote: Bool {
        scheme == .http && !isLoopbackHost
    }

    /// `http://127.0.0.1[:port]` / `http://localhost[:port]` / `[::1]`.
    /// Only meaningful for `.http`/`.https` keys, which are stored as
    /// `scheme://host[:port]`.
    private var isLoopbackHost: Bool {
        guard let url = URL(string: key), let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// ENS keys are stored bare but users expect to see `ens://foo.eth` in
    /// approval sheets — reassemble the scheme for UI rendering only.
    var displayString: String {
        switch scheme {
        case .ens: return "ens://\(key)"
        case .tez: return "tez://\(key)"
        case .openlv: return "Connected browser"
        default: return key
        }
    }

    /// Human label for approval-sheet scheme subtitles.
    var schemeDisplayLabel: String {
        switch scheme {
        case .ens: return "via Swarm (ENS name)"
        case .tez: return "Tezos Domains name"
        case .bzz: return "Swarm content-address"
        case .https: return "Web over HTTPS"
        case .http: return "Web over HTTP"
        case .ipfs: return "IPFS content-address"
        case .ipns: return "IPNS name"
        case .rad: return "Radicle"
        case .web3: return "Onchain app (contract-hosted)"
        case .other: return "Unknown origin"
        case .openlv: return "Remote signing session (OpenLV)"
        }
    }

    static func from(displayURL: URL?) -> OriginIdentity? {
        guard let url = displayURL else { return nil }
        return from(string: url.absoluteString)
    }

    /// Desktop's `isEnsHost` — the single predicate for supported name
    /// suffixes on both platforms. Delegates to `NameSystem` so the
    /// suffix set can't drift between permission keying and resolution.
    static func isEnsHost<S: StringProtocol>(_ host: S) -> Bool {
        NameSystem.isSupportedName(host)
    }

    static func from(string raw: String) -> OriginIdentity? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Desktop's regex `^[a-z0-9-]+\.(eth|box|wei|gwei)` is unanchored at
        // end, so `foo.ethereum.com` matches as ENS. Parity means we keep the
        // quirk. Splitting on /, ?, AND # collapses hash-routed SPAs
        // (`name.eth#/swap`) and share-link queries to the canonical bare name.
        if trimmed.range(
            of: #"^[a-z0-9-]+\.(eth|box|wei|gwei|tez)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            let host = trimmed.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
            return .init(key: host.lowercased(), scheme: TezosDomains.isName(host) ? .tez : .ens)
        }

        // `tez://name.tez/...` (the tab's display form for a Tezos Domains
        // page) keys like the bare name, as `ens://` does for ENS.
        if trimmed.lowercased().hasPrefix("tez://") {
            let tail = trimmed.dropFirst("tez://".count)
            let name = tail.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
            guard TezosDomains.isName(name) else { return nil }
            return .init(key: name.lowercased(), scheme: .tez)
        }

        // Contract-hosted apps: friendly or canonical form, either way
        // the key is chain-scoped so a different chain is a different
        // app and never inherits grants (desktop origin-utils parity).
        if trimmed.lowercased().hasPrefix("\(OnchainAppRef.scheme)://") {
            guard let url = URL(string: trimmed), let (app, _) = OnchainAppRef.parse(url) else { return nil }
            return .init(key: app.permissionKey, scheme: .web3)
        }

        let ensPrefix = "ens://"
        if trimmed.lowercased().hasPrefix(ensPrefix) {
            let tail = trimmed.dropFirst(ensPrefix.count)
            let name = tail.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
            guard !name.isEmpty else { return nil }
            return .init(key: name.lowercased(), scheme: .ens)
        }

        // Dweb schemes preserve ref case (multi-base hashes are case-sensitive).
        let dwebSchemes: [(String, Scheme)] = [
            ("bzz", .bzz), ("ipfs", .ipfs), ("ipns", .ipns), ("rad", .rad),
        ]
        for (name, enumCase) in dwebSchemes {
            let prefix = "\(name)://"
            if trimmed.lowercased().hasPrefix(prefix) {
                let tail = trimmed.dropFirst(prefix.count)
                let ref = tail.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
                guard !ref.isEmpty else { return nil }
                // Name-host carve-out (desktop origin-utils.js): an ENS site
                // served over a transport scheme keeps its bare name as the
                // permission key — `ipfs://myapp.eth/docs` → `myapp.eth` —
                // so grants don't fork between the `ens://` and transport
                // displays of the same site, and wallet eligibility follows
                // the name, not the transport. rad:// is excluded, matching
                // desktop's separate no-carve-out rad branch.
                if enumCase != .rad, isEnsHost(ref) {
                    return .init(key: ref.lowercased(), scheme: .ens)
                }
                if enumCase != .rad, TezosDomains.isName(ref) {
                    return .init(key: ref.lowercased(), scheme: .tez)
                }
                return .init(key: "\(name)://\(ref)", scheme: enumCase)
            }
        }

        // JS `URL.origin` strips default ports 80/443; Swift URL doesn't.
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           let host = url.host?.lowercased(),
           !host.isEmpty {
            var origin = "\(scheme)://\(host)"
            if let port = url.port,
               !(scheme == "https" && port == 443),
               !(scheme == "http" && port == 80) {
                origin += ":\(port)"
            }
            let enumCase: Scheme
            switch scheme {
            case "https": enumCase = .https
            case "http": enumCase = .http
            default: enumCase = .other
            }
            return .init(key: origin, scheme: enumCase)
        }

        return .init(key: trimmed, scheme: .other)
    }
}
