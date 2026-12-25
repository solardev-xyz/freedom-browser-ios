import CoreKit
import Foundation
import Observation

/// A site that is connected to one of the wallet's accounts.
nonisolated struct SiteConnection: Decodable, Identifiable, Equatable, Sendable {
    /// A contract call the site may make without asking, for 30 days.
    struct Rule: Decodable, Equatable, Sendable {
        let to, selector: String
        let chainId: Int
        let maxValue: String?
        let grantedAt: Double?
    }

    private struct Always: Decodable, Equatable, Sendable {
        struct Limited: Decodable, Equatable, Sendable {
            struct Signing: Decodable, Equatable, Sendable { let grantedAt: Double? }

            let signing: Signing?
            let transactions: [Rule]?
        }

        let limited: Limited?
    }

    /// What its permissions are under.
    let origin: String
    let walletIndex: Int
    let chainId: Int?
    private let connectedAt: Double
    private let lastUsed: Double
    private let autoApprove: Always?

    var id: String { origin }
    var connected: Date { Date(timeIntervalSince1970: connectedAt / 1000) }
    var used: Date { Date(timeIntervalSince1970: lastUsed / 1000) }
    /// It may have messages signed without asking.
    var signsAlways: Bool { autoApprove?.limited?.signing != nil }
    var rules: [Rule] { autoApprove?.limited?.transactions ?? [] }
}

/// The connected sites, as the engine has them. Pages hear of a change here,
/// whoever made it.
@MainActor
@Observable
final class SiteConnections: CoreListener {
    /// The one that was used last comes first.
    private(set) var all: [SiteConnection] = []

    @ObservationIgnored private let runtime: CoreRuntime
    @ObservationIgnored private let wallet: PhoneWallet
    @ObservationIgnored private let pages: CorePages
    /// Nil until the engine has said it once: what is there then is no
    /// change.
    @ObservationIgnored private var told: [String: String]?
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(runtime: CoreRuntime, wallet: PhoneWallet, pages: CorePages) {
        self.runtime = runtime
        self.wallet = wallet
        self.pages = pages
        runtime.add(self)
    }

    subscript(key: String) -> SiteConnection? { all.first { $0.origin == key } }

    func began(_ run: CoreRuntime.Run) { if run.oldApp == .done { readAgain() } }
    func ended(_: CoreEnd) {}

    func heard(_ event: CoreEvent) {
        guard event.name == "approval.changed", event.data(Changed.self)?.store == "dapp" else { return }
        readAgain()
    }

    private func readAgain() {
        let before = reading
        reading = Task {
            await before?.value
            try? await read()
        }
    }

    private func read() async throws {
        let found: Records = try await runtime.ask("approval.grants", Named(store: "dapp"), deadline: .immediate)
        // A new account may be the one it is connected to.
        if found.records.contains(where: { address(of: $0) == nil }) { try await wallet.read() }
        all = found.records
        var accounts: [String: String] = [:]
        for site in all { accounts[site.origin] = address(of: site) }
        if let told {
            for key in Set(told.keys).union(accounts.keys) where told[key] != accounts[key] {
                pages.accountsChanged(to: accounts[key].map { [$0] } ?? [], of: key, isNew: told[key] == nil)
            }
        }
        told = accounts
    }

    func address(of site: SiteConnection) -> String? {
        wallet.accounts.first { $0.index == site.walletIndex }?.address
    }

    // MARK: - Taking back

    /// The site can ask again at any time.
    func disconnect(_ key: String) async throws { try await revoke(key, "grant") }

    func stopSigning(_ key: String) async throws { try await revoke(key, "signing") }

    func remove(_ rule: SiteConnection.Rule, of key: String) async throws {
        try await revoke(key, ["transaction": [
            "to": .string(rule.to), "selector": .string(rule.selector), "chain_id": .number(Double(rule.chainId)),
        ]])
    }

    private func revoke(_ key: String, _ what: JSONValue) async throws {
        let _: CoreSession.Nothing = try await runtime.ask(
            "approval.revoke", Revoked(store: "dapp", key: key, what: what), deadline: .immediate
        )
        try await read()
    }

    nonisolated private struct Changed: Decodable { let store: String }
    nonisolated private struct Records: Decodable { let records: [SiteConnection] }
    nonisolated private struct Named: Encodable { let store: String }
    nonisolated private struct Revoked: Encodable { let store, key: String; let what: JSONValue }
}
