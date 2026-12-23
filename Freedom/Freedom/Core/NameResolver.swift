import CoreKit
import Foundation
import MyotisKit
import web3

/// An address a name leads to on one network.
struct ResolvedAddress: Equatable {
    let address: EthereumAddress
    /// The name has no record for the network, and this is its Ethereum
    /// address. The same key usually controls both, but not always.
    let isEthereumFallback: Bool
    let trust: ENSTrust
}

/// Every name the app looks up: ENS, WNS and GNS on Ethereum, `.tez` on
/// Tezos. freedom-core does the work; this gives it the user's settings and
/// turns its answers into what the app shows.
@MainActor
@Observable
final class NameResolver: ENSResolving {
    @ObservationIgnored private let naming: CoreNaming
    @ObservationIgnored private let settings: SettingsStore

    static let tezosServers = [
        "https://tezos-mainnet.octez.io", "https://rpc.tzkt.io/mainnet", "https://rpc.tzbeta.net",
    ].compactMap(URL.init(string:))

    init(
        runtime: CoreRuntime, settings: SettingsStore, chains: ChainStore, myotis: any LightClient,
        deadline: Duration = .seconds(120)
    ) {
        self.settings = settings
        naming = CoreNaming(
            runtime: runtime,
            configure: { Self.configuration(settings: settings, chains: chains, endpoints: $0) },
            availability: {
                .init(
                    ready: myotis.isReady(chainId: MyotisNetwork.mainnet.chainId),
                    enabled: settings.isMyotisEnabled(chainID: Chain.mainnetID)
                )
            },
            deadline: deadline
        )
    }

    /// Forgets every answer: after the settings were edited.
    func invalidate() { naming.reset() }

    /// The light client became ready for a chain, or stopped being it.
    /// Answers from other sources give way to its own, and its own to
    /// theirs. Names are on Ethereum, so no other chain changes any.
    func lightClientChanged(chainId: UInt64) {
        if chainId == MyotisNetwork.mainnet.chainId { naming.lightClientChanged() }
    }

    static func configuration(
        settings: SettingsStore, chains: ChainStore, endpoints: CoreEndpoints
    ) -> (NamingConfiguration, [CoreEndpoints.Server]) {
        func reference(_ url: URL) -> String { endpoints.reference(to: .init(url: url, purpose: .names)) }
        let servers = Array(
            chains.rpcURLs(forChainID: Chain.mainnetID).compactMap(URL.init(server:)).prefix(CoreEndpoints.maxServers)
        )
        // With a server of their own, the user wants that one or none.
        let own = settings.ensRpcUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let direct = own.isEmpty ? servers.first : URL(server: own)
        let tezos = tezosServers.map { CoreEndpoints.Server(url: $0, purpose: .tezos) }
        let configuration = NamingConfiguration(
            rpc: zip(servers, CoreEndpoints.providers(of: servers)).map {
                .init(endpoint: reference($0), provider: $1)
            },
            direct: direct.map { .init(endpoint: reference($0), user_configured: !own.isEmpty) },
            policy: .init(
                order: settings.ensEnabledResolutionMethods.map {
                    switch $0 {
                    case .myotis: "myotis"
                    case .quorum: "quorum"
                    case .direct: "direct"
                    }
                },
                prefer_verified: settings.ensPreferVerified
            ),
            quorum: .init(
                k: settings.ensQuorumK, m: settings.ensQuorumM, timeout_ms: settings.ensQuorumTimeoutMs,
                anchor: settings.ensBlockAnchor.rawValue, anchor_ttl_ms: settings.ensBlockAnchorTtlMs
            ),
            myotis_enabled: settings.isMyotisEnabled(chainID: Chain.mainnetID),
            tezos: tezos.map(endpoints.reference(to:)),
            asksGateways: settings.enableCcipRead
        )
        let named = (servers + [direct].compactMap(\.self)).map { CoreEndpoints.Server(url: $0, purpose: .names) }
        return (configuration, named + tezos)
    }

    // MARK: - Content

    /// Content only: a `.tez` name that publishes a website elsewhere
    /// throws, since `ipfs://name.tez/…` can't be served from it.
    func resolveContent(_ name: String) async throws -> ENSResolvedContent {
        switch try await resolveName(name) {
        case .content(let content): return content
        case .web(let url, _): throw TezosDomainsError.notContent(url)
        }
    }

    func resolveName(_ name: String) async throws -> NameResolution {
        if TezosDomains.isName(name) { return try await resolveTezos(name.lowercased()) }
        let answer: CoreNaming.Answer<Wire.Content> = try await lookup(
            "naming.resolve_content", NameParams(name: name), in: .ens
        )
        let result = answer.result
        let trust = try trust(of: answer, result.trust)
        switch result.type {
        case "ok":
            guard let codec = result.protocol.flatMap(ENSContentCodec.init(scheme:)), let name = result.name,
                  let content = result.decoded,
                  // `ipns://example.com` already means what DNS says about
                  // it, so a name like that is loaded by its content's key.
                  let page = Self.page(codec, at: codec == .ipns && !name.isOnlyAName ? content : name)
            else { throw ENSResolutionError.failed("the answer can't be read") }
            return .content(ENSResolvedContent(name: name, uri: page, contentRef: content, codec: codec, trust: trust))
        case "not_found":
            guard let reason = result.reason.flatMap(ENSNotFoundReason.init(wire:)) else {
                throw failed(result.error ?? "nothing was found")
            }
            throw ENSResolutionError.notFound(reason)
        case "conflict":
            throw conflict(result.groups, trust, answer.host)
        case "unsupported":
            throw ENSResolutionError.unsupportedCodec(rawBytes: result.contentHash?.web3.hexData ?? Data(), trust: trust)
        default:
            throw failed(result.error)
        }
    }

    private func resolveTezos(_ name: String) async throws -> NameResolution {
        let answer: CoreNaming.Answer<Wire.Content>
        do {
            answer = try await lookup("naming.resolve_tezos", NameParams(name: name), in: .tezos)
        } catch ENSResolutionError.failed(let message) {
            throw TezosDomainsError.unavailable(reason: message)
        }
        let result = answer.result
        let reason = result.reason ?? "no website record"
        switch result.type {
        case "ok":
            let trust = try trust(of: answer, result.trust)
            guard let uri = result.uri.flatMap(URL.init(string:)) else {
                throw TezosDomainsError.unsupported(reason: "invalid website URI")
            }
            guard let codec = result.protocol.flatMap(ENSContentCodec.init(scheme:)) else {
                return .web(uri, trust: trust)
            }
            // The scheme handler puts the website's path in front.
            guard let page = Self.page(codec, at: name, path: "/"), let content = result.decoded else {
                throw TezosDomainsError.unsupported(reason: "invalid website URI")
            }
            return .content(ENSResolvedContent(
                name: name, uri: page, contentRef: content, codec: codec, trust: trust, basePath: result.basePath ?? ""
            ))
        case "not_found": throw TezosDomainsError.notFound(reason: reason)
        case "unsupported": throw TezosDomainsError.unsupported(reason: reason)
        case "conflict": throw conflict(result.groups, try trust(of: answer, result.trust), answer.host)
        default: throw TezosDomainsError.unavailable(reason: reason)
        }
    }

    /// Where a page is loaded: at the name, not at what it leads to today.
    /// Its cookies and storage then outlast the site's next version.
    private static func page(_ codec: ENSContentCodec, at host: String, path: String = "") -> URL? {
        // Unlike `URL(string:)`, this takes a name with an emoji.
        var components = URLComponents()
        components.scheme = codec.scheme
        components.host = host
        components.path = path
        return components.url
    }

    // MARK: - Addresses

    /// The address `name` leads to on `chainID`: the network's own record,
    /// the one for every network, or the Ethereum address.
    func resolveAddress(_ name: String, chainID: Int = Chain.mainnetID) async throws -> ResolvedAddress {
        guard Self.chainIDs.contains(chainID) else { throw ENSResolutionError.unsupportedChain(chainID: chainID) }
        let answer: CoreNaming.Answer<Wire.Address> = try await lookup(
            "naming.resolve_address", AddressParams(name: name, chain_id: chainID), in: .ens
        )
        let result = answer.result
        if result.success, let address = result.address {
            return ResolvedAddress(
                address: EthereumAddress(address), isEthereumFallback: result.record == "ethereum",
                trust: try trust(of: answer, result.trust)
            )
        }
        switch result.reason {
        case "NO_ADDRESS":
            throw ENSResolutionError.notFound(.emptyAddress)
        case "CHAIN_UNSUPPORTED":
            throw ENSResolutionError.notSupportedOnChain(system: NameSystem.forName(name), chainID: chainID)
        case "CONFLICT":
            throw conflict(result.groups, try trust(of: answer, result.trust), answer.host)
        default:
            throw failed(result.error)
        }
    }

    /// The networks ENS has records for: their coin types fit 32 bits, with
    /// the highest one set.
    private static let chainIDs = 1...Int(Int32.max)

    /// The name an address goes by on `chainID`.
    func reverseResolve(address: EthereumAddress, chainID: Int = Chain.mainnetID) async throws -> AddressName {
        guard Self.chainIDs.contains(chainID) else { throw ENSResolutionError.unsupportedChain(chainID: chainID) }
        let answer: CoreNaming.Answer<Wire.Reverse> = try await lookup(
            "naming.resolve_reverse", ReverseParams(address: address.asString(), chain_id: chainID), in: .ens
        )
        let result = answer.result
        if result.success, let name = result.name {
            return .primary(name, result.trust.map(ENSTrustLevel.init) ?? .unverified)
        }
        switch result.reason {
        case "NO_REVERSE", "CONFLICT": return .none
        // Its letters may only look like the name they claim to be.
        case "UNVERIFIED" where result.unverifiedCause == "unnormalized": return .claimed(nil)
        case "UNVERIFIED": return .claimed(result.claimedName)
        default: throw failed(result.error)
        }
    }

    // MARK: - Failures

    private func lookup<Result: Decodable & Sendable>(
        _ method: String, _ params: some Encodable & Sendable, in system: CoreNaming.System
    ) async throws -> CoreNaming.Answer<Result> {
        do {
            return try await naming.lookup(method, params, in: system)
        } catch let failure as CoreNaming.Failure {
            if let split = failure.disagreement {
                throw ENSResolutionError.anchorDisagreement(
                    largestBucketSize: split.largest, total: split.answered, threshold: split.needed
                )
            }
            throw failed(failure.message)
        } catch let end as CoreEnd {
            throw ENSResolutionError.engineEnded(end)
        }
    }

    /// The engine's own words for why there is no answer.
    private func failed(_ message: String?) -> ENSResolutionError {
        let message = message ?? "the answer can't be read"
        // It only knows that no gateway answered, not that the user doesn't
        // want any asked.
        guard !settings.enableCcipRead else { return .failed(message) }
        if message.contains("CCIP gateways") { return .notFound(.ccipDisabled) }
        // Of servers that all failed, it doesn't even say how.
        guard message.hasPrefix("No enabled name-resolution method") || message.contains("RPC providers failed for")
        else { return .failed(message) }
        return .failed("\(message). It may need an offchain gateway (CCIP-Read), which is off in Settings → Advanced")
    }

    /// Every answer that is used says how sure it is.
    private func trust(of answer: CoreNaming.Answer<some Sendable>, _ trust: Wire.Trust?) throws -> ENSTrust {
        guard let trust else { throw ENSResolutionError.failed("the answer can't be read") }
        return ENSTrust(trust, host: answer.host)
    }

    private func conflict(
        _ groups: [Wire.Group]?, _ trust: ENSTrust, _ host: (Wire.Server) -> String
    ) -> ENSResolutionError {
        .conflict(groups: (groups ?? []).map { ENSConflictGroup($0, host: host) }, trust: trust)
    }
}

private extension String {
    /// Its ending means nothing in DNS.
    var isOnlyAName: Bool { NameSystem.navigableSuffixes.contains(where: hasSuffix) }
}

nonisolated private struct NameParams: Encodable, Sendable { let name: String }
nonisolated private struct AddressParams: Encodable, Sendable { let name: String; let chain_id: Int }
nonisolated private struct ReverseParams: Encodable, Sendable { let address: String; let chain_id: Int }
