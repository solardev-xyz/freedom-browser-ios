import Foundation
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "OnchainApp")

/// Fetches an ERC-8244 document: one `html()` read at `latest`, through the
/// chain's configured sources like every other, and with *who answered* on
/// the result. The gate needs that: a document only a public RPC vouched for
/// must not run until the user says so, and one that servers disagreed about
/// must not run at all.
@MainActor
final class OnchainAppLoader {
    private let chains: any ChainReading
    private let chainStore: ChainStore

    init(chains: any ChainReading, chainStore: ChainStore) {
        self.chains = chains
        self.chainStore = chainStore
    }

    func load(_ app: OnchainAppRef) async throws -> OnchainAppDocument {
        guard let chain = chainStore.chain(id: app.chainID) else {
            throw OnchainAppError.unknownChain(chainID: app.chainID)
        }
        let document: ChainDocument
        do {
            document = try await chains.document(of: app)
        } catch let failure as ChainFailure {
            throw OnchainAppError(failure)
        }
        log.info(
            "[onchain] html() chain=\(chain.id) via \(document.trust.method.rawValue, privacy: .public): \(document.standing.rawValue, privacy: .public)"
        )
        return OnchainAppDocument(
            html: document.html,
            provenance: OnchainAppProvenance(
                app: app, networkName: chain.displayName, htmlHash: document.hash, standing: document.standing,
                trust: document.trust
            )
        )
    }
}

private extension OnchainAppError {
    init(_ failure: ChainFailure) {
        self = if failure.isTooLarge {
            .tooLarge
        } else if failure.isNoPage || failure.code == 3 || failure.data != nil {
            // A revert is the contract's answer: not an app.
            .notAnApp(detail: failure.message)
        } else if failure.isTimeout {
            .timedOut
        } else {
            .unreachable
        }
    }
}

/// Process-lifetime memory of documents the user chose to run despite
/// an unverified fetch. Keyed by chain + contract + exact HTML hash, so
/// changed bytes warn again; never persisted (desktop parity).
@MainActor
final class OnchainApprovals {
    static let shared = OnchainApprovals()

    static let capacity = 1024
    private var approved: [String] = []
    private var index: Set<String> = []

    init() {}

    private static func key(_ p: OnchainAppProvenance) -> String {
        "\(p.app.chainID):\(p.app.lowercasedAddress):\(p.htmlHash.lowercased())"
    }

    func isApproved(_ provenance: OnchainAppProvenance) -> Bool {
        index.contains(Self.key(provenance))
    }

    func approve(_ provenance: OnchainAppProvenance) {
        let key = Self.key(provenance)
        guard !index.contains(key) else { return }
        if approved.count >= Self.capacity {
            let evicted = approved.removeFirst()
            index.remove(evicted)
        }
        approved.append(key)
        index.insert(key)
    }
}

/// The chain an onchain-app tab is pinned to. Shared between the tab and
/// its `RPCRouter` so every EIP-1193 read, gas estimate and signature
/// for the app happens on the chain in its origin, whatever the wallet's
/// global active chain is.
@MainActor
final class OnchainChainPin {
    var chainID: Int?
    init() {}
}
