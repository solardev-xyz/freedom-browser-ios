import CoreKit
import Foundation
import web3

/// A question of the engine's to the user about what a page asked for
/// (freedom-core's design 0012). The engine says what is shown, and does
/// what was agreed to, so nothing here is worked out from the page's words.
@MainActor
final class CorePrompt: Identifiable {
    enum Kind {
        case connect(ConnectView)
        case sign(SignView)
        case send(SendView)
        /// An "Always allow" would answer, and the wallet is locked.
        case unlock
        case swarm(SwarmQuestion)
        case radicle(RadicleQuestion)
    }

    enum Decision: Equatable {
        /// With what the user picked, as the engine offered it.
        case approved(JSONValue)
        case rejected
        /// Nobody decided: the page is gone, or whoever asked.
        case closed(Reason)

        enum Reason: String { case navigated, closed, cancelled }
    }

    let id: String
    let site: SiteIdentity
    let kind: Kind
    private var decided: Decision?
    private var waiting: CheckedContinuation<Decision, Never>?
    /// Each ends when this is decided.
    private var watchers: [AsyncStream<Never>.Continuation] = []

    init(id: String, site: SiteIdentity, kind: Kind) {
        self.id = id
        self.site = site
        self.kind = kind
    }

    /// The first answer counts. A sheet that is swiped away answers too.
    func decide(_ decision: Decision) {
        guard decided == nil else { return }
        decided = decision
        waiting?.resume(returning: decision)
        waiting = nil
        watchers.forEach { $0.finish() }
        watchers = []
    }

    /// Returns when it is decided, whoever asked, or when the task is
    /// cancelled.
    func over() async {
        guard decided == nil else { return await Task.yield() }
        let (end, watcher) = AsyncStream.makeStream(of: Never.self)
        watchers.append(watcher)
        for await _ in end {}
    }

    /// Asked for once, by whoever shows it.
    func decision() async -> Decision {
        if let decided { return decided }
        return await withCheckedContinuation { waiting = $0 }
    }
}

/// Who is asking, as the user is told.
nonisolated enum SiteIdentity: Equatable, Sendable {
    case page(OriginIdentity)
    /// The computer that is paired with this phone.
    case pairedBrowser

    /// What its permissions are under.
    var key: String {
        switch self {
        case .page(let origin): origin.key
        case .pairedBrowser: "openlv://remote"
        }
    }
}

nonisolated extension OriginIdentity {
    /// Of the page the user sees under this address. The engine says what
    /// its permissions are kept under; nil for a page that can't be told
    /// from others.
    init?(page address: URL) {
        guard let key = CorePageKey.key(of: address.absoluteString) else { return nil }
        let scheme = key.range(of: "://").map { Scheme(rawValue: String(key[..<$0.lowerBound])) ?? .other }
        self.init(key: key, scheme: scheme ?? (TezosDomains.isName(key) ? .tez : .ens))
    }
}

// MARK: - What is shown

nonisolated struct AccountView: Decodable, Equatable, Identifiable, Sendable {
    let index: Int
    let name: String
    let address: String?

    var id: Int { index }
}

nonisolated struct NetworkView: Decodable, Equatable, Sendable {
    let id: Int
    let name: String?
    let symbol: String?

    var label: String { name ?? "Chain \(id)" }
}

nonisolated struct ConnectView: Decodable, Equatable, Sendable {
    let accounts: [AccountView]
    let defaultIndex: Int?
    let chain: NetworkView
}

nonisolated struct SignView: Decodable, Equatable, Sendable {
    struct Message: Decodable, Equatable, Sendable {
        let hex: String
        /// 32 bytes, which may be the hash of anything.
        let rawHash: Bool

        /// The text it is, if it is one that can be shown whole.
        var text: String? {
            guard let bytes = hex.web3.hexData, let text = String(data: bytes, encoding: .utf8) else { return nil }
            let hides = text.unicodeScalars.contains {
                $0.properties.generalCategory == .control && !["\n", "\r", "\t"].contains($0)
                    || [.format, .surrogate, .privateUse, .unassigned].contains($0.properties.generalCategory)
                    && !Self.joiners.contains($0)
            }
            return hides ? nil : text
        }

        /// Emoji are made of these.
        private static let joiners: Set<Unicode.Scalar> = ["\u{200D}", "\u{200C}"]
    }

    struct TypedData: Decodable, Equatable, Sendable {
        let hash: String
        let view: JSONValue
        let warnings: [String]
    }

    struct Named: Decodable, Equatable, Sendable { let name: String }

    let account: AccountView
    let chain: NetworkView
    let message: Message?
    let typedData: TypedData?
    /// The names of the networks the warnings speak of, by their numbers.
    let chains: [String: Named]?
    /// Set from what the engine offers.
    var offersAlways = false

    private enum CodingKeys: CodingKey { case account, chain, message, typedData, chains }
}

nonisolated struct SendView: Decodable, Equatable, Sendable {
    struct Payment: Decodable, Equatable, Sendable { let to, value, data: String }

    struct Fee: Decodable, Equatable, Sendable {
        let gasLimit: String?
        /// The most it can cost, in the network's own coin.
        let estimate: String?
    }

    struct FeeCheck: Decodable, Equatable, Sendable {
        /// Whether there was something to compare the fee with.
        let comparable: Bool?
        /// It is far more than is usual now, and how many times as much.
        let above: Bool?
        let ratio: String?
        /// The user has to agree to it by itself.
        let askAgain: Bool?
    }

    let account: AccountView
    let chain: NetworkView
    let tx: Payment
    let fee: Fee?
    let feeCheck: FeeCheck?
    /// The user has approved the payment, and the fee has risen since.
    let feeAskAgain: Bool
    /// The engine takes a rule for payments like this.
    let alwaysAllow: Bool
}
