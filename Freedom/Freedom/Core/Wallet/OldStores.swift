import Foundation
import Security
import SwiftData

/// What the app kept by itself before freedom-core kept it (freedom-core's
/// design 0021). It is read once, for the engine to take over, and so
/// strictly: what doesn't read is an error, and never an empty list.
@MainActor
struct OldStores {
    enum Store: String, CaseIterable, Sendable {
        /// In the order the engine takes them: the rest go by the accounts,
        /// and what belongs to a connected site by the connections.
        case accounts, dapp, swarm, manifests, feeds, radicle, published, payments

        /// Those that mean nothing without the wallet they were for.
        static let ofTheWallet: Set<Store> = [.accounts, .dapp, .feeds]
    }

    let context: ModelContext
    let defaults: UserDefaults
    let folder: URL

    init(context: ModelContext, defaults: UserDefaults = .standard, folder: URL = .applicationSupportDirectory) {
        self.context = context
        self.defaults = defaults
        self.folder = folder
    }

    // MARK: - What there is

    /// False only where the app surely never kept anything on this phone.
    /// Saying so is for good.
    var mayHaveAny: Bool {
        OldKeychain.mayHaveAny || Store.allCases.contains(where: mayHave)
    }

    /// Whether some of it needs the wallet it was for, as what doesn't read
    /// may. A wallet that isn't in the Keychain may still be on its way there
    /// then.
    var needWallet: Bool {
        do {
            return try accounts().count > 1 || count(DappPermission.self) > 0 || count(SwarmFeedRecord.self) > 0
                || count(SwarmFeedIdentity.self) > 0
        } catch {
            return true
        }
    }

    private func mayHave(_ store: Store) -> Bool {
        do {
            return switch store {
            case .accounts: defaults.object(forKey: WalletDefaults.userWallets) != nil
            case .dapp: try count(DappPermission.self) > 0
            case .swarm: try count(SwarmPermission.self) > 0 || exists(claimsFile)
            case .manifests: exists(manifestsFile)
            case .feeds: try count(SwarmFeedRecord.self) + count(SwarmFeedIdentity.self) > 0
            case .radicle: try count(RadiclePermission.self) > 0
            case .published: try count(SwarmPublishHistoryRecord.self) > 0
            case .payments: try count(WalletTransactionRecord.self) > 0
            }
        } catch {
            return true
        }
    }

    // MARK: - Reading

    func rows(of store: Store) throws -> [JSONValue] {
        switch store {
        case .accounts: try accounts()
        case .dapp: try dapp()
        case .swarm:
            try swarmSites() + {
                do { return try claims() } catch { throw ClaimsUnreadable(error: error) }
            }()
        case .manifests: try manifests()
        case .feeds: try feeds()
        case .radicle: try radicle()
        case .published: try published()
        case .payments: try payments()
        }
    }

    private func accounts() throws -> [JSONValue] {
        struct Account: Decodable { let index: Int; let name: String; let hidden: Bool }
        guard let kept = defaults.object(forKey: WalletDefaults.userWallets) else {
            // It was written with the first change of it.
            return [["index": 0, "name": .string(WalletAccount.defaultName(for: 0)), "hidden": false, "active": true]]
        }
        guard let kept = kept as? Data else { throw CocoaError(.coderReadCorrupt) }
        let accounts = try JSONDecoder().decode([Account].self, from: kept)
        let chosen = defaults.integer(forKey: WalletDefaults.activeUserWalletIndex)
        let active = accounts.contains { $0.index == chosen && !$0.hidden } ? chosen : 0
        return accounts.map {
            [
                "index": .int($0.index), "name": .string($0.name), "hidden": .bool($0.hidden),
                "active": .bool($0.index == active),
            ]
        }
    }

    private func dapp() throws -> [JSONValue] {
        let kept = defaults.integer(forKey: WalletDefaults.activeChainID)
        let selected = kept == 0 ? Chain.defaultChain.id : kept
        return try all(DappPermission.self).map {
            [
                "origin": .string($0.origin), "account": .string($0.account),
                // A site that lives in a contract was on that one's network.
                "chain_id": .int(URL(string: $0.origin).flatMap(OnchainAppRef.parse)?.app.chainID ?? selected),
                "granted_at_ms": .date($0.grantedAt), "last_used_at_ms": .date($0.lastUsedAt),
            ]
        }
    }

    /// The connected sites, and with them what they were allowed.
    private func swarmSites() throws -> [JSONValue] {
        try all(SwarmPermission.self).map { site in
            var row: [String: JSONValue] = [
                "origin": .string(site.origin),
                "connected_at_ms": .date(site.connectedAt), "last_used_at_ms": .date(site.lastUsedAt),
            ]
            if let granted = site.messagingGrantedAt { row["messaging_at_ms"] = .date(granted) }
            if let granted = site.storageGrantedAt { row["storage_at_ms"] = .date(granted) }
            return ["site": .object(row)]
        }
    }

    /// Which site added which of the user's batches.
    private func claims() throws -> [JSONValue] {
        struct Claim: Decodable { let origin: String; let relay: String?; let addedAt: Date }
        struct File: Decodable { let claims: [String: Claim] }
        guard exists(claimsFile) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = try decoder.decode(File.self, from: Data(contentsOf: claimsFile))
        return file.claims.sorted { $0.key < $1.key }.map { batch, claim in
            ["claim": [
                "batch": .string(batch), "origin": .string(claim.origin), "relay": .init(claim.relay),
                "added_at_ms": .date(claim.addedAt),
            ]]
        }
    }

    struct ClaimsUnreadable: LocalizedError {
        let error: any Error
        var errorDescription: String? { WalletFailure.text(error) }
    }

    /// For a file of claims that doesn't read. The engine then says of every
    /// batch that another site may be using it.
    func swarmWithoutClaims() throws -> [JSONValue] { try swarmSites() }

    private func manifests() throws -> [JSONValue] {
        struct File: Decodable { let records: [String: JSONValue] }
        guard exists(manifestsFile) else { return [] }
        let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: manifestsFile))
        return file.records.sorted { $0.key < $1.key }.map { ["origin": .string($0), "record": $1] }
    }

    /// What goes with a store, and is in another one's rows: which feeds a
    /// site may write is with its connection.
    func notInRows(of store: Store) throws -> [JSONValue] {
        store == .swarm ? try mayWriteFeeds().map { .string($0) } : []
    }

    private func mayWriteFeeds() throws -> Set<String> {
        Set(try all(SwarmPermission.self).filter { $0.feedGrantedAt != nil }.map(\.origin))
    }

    private func feeds() throws -> [JSONValue] {
        // That a site has a key is no permission: it outlives one that was
        // taken back.
        let mayWrite = try mayWriteFeeds()
        let sites = try all(SwarmFeedIdentity.self).map { site -> JSONValue in
            ["site": [
                "origin": .string(site.origin), "key": .init(Self.key(of: site)),
                "granted_at_ms": .date(site.grantedAt), "may_write": .bool(mayWrite.contains(site.origin)),
            ]]
        }
        // Nothing kept the old app from writing one twice. The later is the
        // one it read.
        var newest: [[String]: SwarmFeedRecord] = [:]
        for feed in try all(SwarmFeedRecord.self) {
            let name = [feed.origin, feed.name]
            if newest[name].map({ $0.createdAt > feed.createdAt }) != true { newest[name] = feed }
        }
        let feeds = newest.values.sorted { ($0.origin, $0.name) < ($1.origin, $1.name) }
        return sites + feeds.map { feed in
            ["feed": [
                "origin": .string(feed.origin), "name": .string(feed.name), "topic": .string(feed.topic),
                "owner": .string(feed.owner), "manifest": .string(feed.manifestReference),
                "created_at_ms": .date(feed.createdAt), "updated_at_ms": .init(feed.lastUpdatedAt),
                "reference": .init(feed.lastReference),
            ]]
        }
    }

    /// The engine's name for the key that signs a site's feeds. Another one
    /// would make them someone else's, and nobody would see an update again.
    private static func key(of site: SwarmFeedIdentity) -> String? {
        switch site.identityMode {
        case .beeWallet: "bee-wallet"
        case .appScoped:
            site.recipeIndex.map { "app-scoped:site:\($0)" } ?? site.publisherKeyIndex.map { "app-scoped:\($0)" }
        }
    }

    private func radicle() throws -> [JSONValue] {
        try all(RadiclePermission.self).map {
            [
                "origin": .string($0.origin),
                "connected_at_ms": .date($0.connectedAt), "last_used_at_ms": .date($0.lastUsedAt),
            ]
        }
    }

    private func published() throws -> [JSONValue] {
        try all(SwarmPublishHistoryRecord.self).map {
            [
                "kind": .string($0.kind.rawValue), "name": .init($0.name), "status": .string($0.status.rawValue),
                "reference": .init($0.reference), "tag": .init($0.tagUid), "batch": .init($0.batchId),
                "origin": .string($0.origin), "bytes": .init($0.bytesSize),
                "started_at_ms": .date($0.startedAt), "completed_at_ms": .init($0.completedAt),
                "error": .init($0.errorMessage),
            ]
        }
    }

    private func payments() throws -> [JSONValue] {
        try all(WalletTransactionRecord.self).map {
            [
                "kind": .string($0.kind.rawValue), "chain_id": .int($0.chainID), "tx_hash": .string($0.txHash),
                "from": .string($0.fromAddress), "to": .string($0.toAddress), "asset": .init($0.assetAddress),
                "symbol": .string($0.assetSymbol), "decimals": .int($0.assetDecimals),
                "amount": .string($0.amount), "origin": .init($0.origin), "status": .string($0.status.rawValue),
                "created_at_ms": .date($0.createdAt), "confirmed_at_ms": .init($0.confirmedAt),
                "gas_used": .init($0.gasUsed), "gas_price": .init($0.gasPrice),
                "failure_reason": .init($0.failureReason),
            ]
        }
    }

    // MARK: - Removing

    /// Once the engine has all of it.
    func remove(_ store: Store) throws {
        switch store {
        case .accounts:
            defaults.removeObject(forKey: WalletDefaults.userWallets)
            defaults.removeObject(forKey: WalletDefaults.activeUserWalletIndex)
        case .dapp: try context.delete(model: DappPermission.self)
        case .swarm:
            // If this fails, both are still there for another try.
            if exists(claimsFile) { try FileManager.default.removeItem(at: claimsFile) }
            try context.delete(model: SwarmPermission.self)
        case .manifests: if exists(manifestsFile) { try FileManager.default.removeItem(at: manifestsFile) }
        case .feeds:
            try context.delete(model: SwarmFeedRecord.self)
            try context.delete(model: SwarmFeedIdentity.self)
        case .radicle: try context.delete(model: RadiclePermission.self)
        case .published: try context.delete(model: SwarmPublishHistoryRecord.self)
        case .payments: try context.delete(model: WalletTransactionRecord.self)
        }
        try context.save()
    }

    // MARK: - Helpers

    private var claimsFile: URL { folder.appending(path: "swarm-storage-claims.json") }
    private var manifestsFile: URL { folder.appending(path: "swarm-manifest-grants.json") }

    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
    private func all<Row: PersistentModel>(_: Row.Type) throws -> [Row] { try context.fetch(FetchDescriptor<Row>()) }

    private func count<Row: PersistentModel>(_: Row.Type) throws -> Int {
        try context.fetchCount(FetchDescriptor<Row>())
    }
}

private extension JSONValue {
    static func int(_ number: Int) -> JSONValue { .number(Double(number)) }
    static func date(_ date: Date) -> JSONValue { .int(Int(date.timeIntervalSince1970 * 1000)) }

    init(_ string: String?) { self = string.map(JSONValue.string) ?? .null }
    init(_ number: Int?) { self = number.map(JSONValue.int) ?? .null }
    init(_ date: Date?) { self = date.map(JSONValue.date) ?? .null }
}

/// What the old app has in the Keychain. Only the engine reads its secrets.
nonisolated enum OldKeychain {
    /// True as well where the Keychain doesn't answer.
    static var mayHaveAny: Bool {
        ["com.freedom.wallet", "freedom.radicle"].contains { service in
            var query = items(of: service)
            query[kSecReturnAttributes] = true
            return SecItemCopyMatching(query as CFDictionary, nil) != errSecItemNotFound
        }
    }

    /// The Swarm node's key was in a file, under this.
    static func removeSwarmPassword() {
        var query = items(of: "freedom.swarm")
        query[kSecAttrAccount] = "bee.keystore-password"
        SecItemDelete(query as CFDictionary)
    }

    private static func items(of service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrSynchronizable: kSecAttrSynchronizableAny]
    }
}
