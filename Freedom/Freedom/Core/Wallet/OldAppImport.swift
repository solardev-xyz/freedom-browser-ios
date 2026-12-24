import CoreKit
import CryptoKit
import Foundation
import Observation

/// The wallet of the app before the engine, in one of the Keychain's places.
nonisolated struct OldWallet: Codable, Identifiable, Equatable, Sendable {
    let place: WalletCopy.Place
    let address: String

    var id: String { "\(place.rawValue) \(address)" }
}

/// Takes over what the app before the engine left on the phone
/// (freedom-core's design 0021). Until it is done the engine loads none of
/// it, so nothing is lost by waiting, and nothing half taken is ever used.
@MainActor
@Observable
final class OldAppImport: CoreListener {
    enum State: Equatable {
        /// The engine hasn't said, or can't.
        case unknown
        case working
        /// The wallet has to be opened once, which takes the user.
        case needsWallet(Found)
        case failed(Failure)
        case done
    }

    struct Found: Equatable {
        var wallets: [OldWallet] = []
        /// How many places have one that doesn't read, or not yet: iCloud
        /// may still be bringing it.
        var unread = 0
        /// It has been taken over, and is locked again.
        var isHere = false
    }

    struct Failure: Equatable {
        enum Loss: Equatable {
            case store(OldStores.Store)
            /// Which site added which storage.
            case claims
        }

        /// What the user can go on without. Nil: nothing.
        let loss: Loss?
        let why: String
    }

    private(set) var state = State.unknown

    @ObservationIgnored private let runtime: CoreRuntime
    @ObservationIgnored private let wallet: PhoneWallet
    @ObservationIgnored private let stores: OldStores
    @ObservationIgnored private var work: Task<Void, Never>?
    /// What the user goes on without, and the old app's file of claims if
    /// that doesn't read.
    @ObservationIgnored private var skipped: Set<OldStores.Store> = []
    @ObservationIgnored private var claimsAreLost = false

    init(runtime: CoreRuntime, wallet: PhoneWallet, stores: OldStores) {
        self.runtime = runtime
        self.wallet = wallet
        self.stores = stores
        runtime.add(self)
    }

    // MARK: - The engine

    func began(_ run: CoreRuntime.Run) {
        hasJustMoved = false
        proceed()
    }

    func ended(_: CoreEnd) {}

    func heard(_ event: CoreEvent) {
        guard event.name == "vault.unlocked" else { return }
        if state != .done { proceed() } else if !hasJustMoved { cleanUpWallet() }
    }

    // MARK: - What the user can do

    /// Makes a wallet of the old app the engine's own, also one that iCloud
    /// has brought after the rest was done. iOS asks for a face.
    func open(_ old: OldWallet, withCopy: Bool, recovers: Bool = false) async throws {
        try await hold {
            hasJustMoved = true
            stores.defaults.set(withCopy, forKey: Self.copyWanted)
            stores.defaults.removeObject(forKey: Self.samePhrase)
            _ = try await wallet.takeOver(old, withCopy: withCopy, recovers: recovers)
        }
    }

    /// For one that doesn't read. `isOldOne` is what the user says of it.
    func open(phrase: String, isOldOne: Bool, withCopy: Bool) async throws {
        try await hold {
            stores.defaults.set(isOldOne, forKey: Self.samePhrase)
            _ = try await wallet.restore(phrase: phrase, withCopy: withCopy)
        }
    }

    /// The last choice: the accounts, the sites' connections to the wallet
    /// and their feeds are lost.
    func goOnWithoutWallet() {
        skipped.formUnion(OldStores.Store.ofTheWallet)
        proceed()
    }

    func tryAgain() { proceed() }

    /// Goes on without what doesn't read.
    func skip() {
        guard case .failed(let failure) = state, let loss = failure.loss else { return }
        switch loss {
        case .store(let store): skipped.insert(store)
        case .claims: claimsAreLost = true
        }
        proceed()
    }

    // MARK: - Step by step

    /// The wallet's own events begin the rest, once it is there for good.
    private func hold(_ body: () async throws -> Void) async throws {
        await work?.value
        isHeld = true
        defer {
            isHeld = false
            proceed()
        }
        try await body()
    }

    @ObservationIgnored private var isHeld = false
    /// A wallet of the old app was opened in the engine that runs. The old
    /// one goes only once a later engine has opened the new one.
    @ObservationIgnored private var hasJustMoved = false

    private func proceed() {
        guard !isHeld else { return }
        let before = work
        work = Task {
            await before?.value
            do { try await go() } catch { failed(nil, error) }
        }
    }

    private func go() async throws {
        let run = try await runtime.run()
        switch run.oldApp {
        case .done:
            state = .done
            await cleanUpStores()
        case .taken:
            state = .working
            try await runtime.restart()
        case .open:
            guard try await isWalletReady() else { return }
            state = .working
            guard try await takeStores() else { return }
            try await runtime.restart()
        }
    }

    /// Whether the rest can go on, with the wallet or without.
    private func isWalletReady() async throws -> Bool {
        if skipped.isSuperset(of: OldStores.Store.ofTheWallet) { return true }
        let vault: VaultStatus = try await runtime.ask("vault.status")
        if vault.exists {
            if vault.unlocked { return true }
            state = .needsWallet(Found(isHere: true))
            return false
        }
        let list: Listed = try await runtime.ask("old_wallet.list")
        guard list.wallets.isEmpty && list.failed.isEmpty && !stores.needWallet else {
            state = .needsWallet(Found(wallets: list.wallets, unread: list.failed.count))
            return false
        }
        skipped.formUnion(OldStores.Store.ofTheWallet)
        return true
    }

    /// False where one of them didn't go, which `state` has then.
    private func takeStores() async throws -> Bool {
        let status: Status = try await runtime.ask("old_app.status")
        for store in OldStores.Store.allCases
        where status.taken[store.rawValue] == nil && (store == .swarm || !skipped.contains(store)) {
            do {
                try await take(store)
            } catch let error as CoreError where store == .accounts && error.code == "other_wallet" {
                // The list is of another phrase, and would name this one's
                // accounts wrongly.
                skipped.insert(store)
            } catch {
                failed(loss(of: store, error), error)
                return false
            }
        }
        let _: CoreSession.Nothing = try await runtime.ask(
            "old_app.finish", Finish(without: skipped.subtracting([.swarm]).map(\.rawValue).sorted())
        )
        return true
    }

    /// The engine takes no claims at all if there is one it can't read: it
    /// can't say then which batch that is about.
    private func loss(of store: OldStores.Store, _ error: Error) -> Failure.Loss {
        let isRefused = ["invalid_argument", "too_large"].contains((error as? CoreError)?.code)
        let isAboutClaims = store == .swarm && !claimsAreLost && isRefused
        return error is OldStores.ClaimsUnreadable || isAboutClaims ? .claims : .store(store)
    }

    private func take(_ store: OldStores.Store) async throws {
        // The engine doesn't go on without this one, as it has to know that
        // there may have been claims.
        let isLost = store == .swarm && (claimsAreLost || skipped.contains(store))
        let rows = try skipped.contains(store) ? [] : isLost ? stores.swarmWithoutClaims() : stores.rows(of: store)
        let isSamePhrase = store == .accounts && stores.defaults.bool(forKey: Self.samePhrase)
        var taken = takenRows
        taken[store.rawValue] = try Self.digest(rows)
        takenRows = taken
        var from = 0
        repeat {
            // A request has to fit one frame, which is a mebibyte.
            var to = from, bytes = 0
            while to < rows.count {
                bytes += try JSONEncoder().encode(rows[to]).count + 1
                guard bytes < 512 * 1024 || to == from else { break }
                to += 1
            }
            let _: Answer = try await runtime.ask("old_app.take", Take(
                store: store.rawValue, from: from, rows: Array(rows[from..<to]), last: to == rows.count,
                same_phrase: isSamePhrase ? true : nil, claims: isLost ? "unknown" : nil
            ))
            from = to
        } while from < rows.count
    }

    private func failed(_ loss: Failure.Loss?, _ error: Error) {
        state = .failed(Failure(loss: loss, why: WalletFailure.text(error) ?? "It was stopped."))
    }

    // MARK: - Afterwards

    /// The user typed the phrase in, and said whether it is the old wallet's.
    /// The app may end before the accounts are taken.
    private static let samePhrase = "oldWalletHasSamePhrase"

    /// What each store's rows were when they were taken.
    private var takenRows: [String: String] {
        get { stores.defaults.dictionary(forKey: "oldAppTakenRows") as? [String: String] ?? [:] }
        set { stores.defaults.set(newValue, forKey: "oldAppTakenRows") }
    }

    static func digest(_ rows: [JSONValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var hash = SHA256()
        for row in try rows.map({ try encoder.encode($0).base64EncodedString() }).sorted() { hash.update(data: Data("\(row)\n".utf8)) }
        return Data(hash.finalize()).base64EncodedString()
    }

    /// The rows the engine has, once. What it left stays where it is, and so
    /// does all of a store the user went on without. And all of it stays if
    /// the old app has written since, on a phone that went back to it: nobody
    /// has that, and the stores are about each other.
    private func cleanUpStores() async {
        stores.defaults.removeObject(forKey: Self.samePhrase)
        let taken = takenRows
        guard !taken.isEmpty, let status: Status = try? await runtime.ask("old_app.status") else { return }
        OldKeychain.removeSwarmPassword()
        // What belongs to a connected site goes before the connections: its
        // rows say what the site was allowed.
        let whole = OldStores.Store.allCases.reversed().filter {
            taken[$0.rawValue] != nil && status.taken[$0.rawValue]?.left?.isEmpty == true
        }
        // A connection says which feeds its site may write, and that is with
        // the feeds' rows.
        let compared = Set(whole).union(taken["feeds"] == nil ? [] : [.feeds])
        // What doesn't read or go now may at the next start.
        do {
            guard try compared.allSatisfy({ try Self.digest(stores.rows(of: $0)) == taken[$0.rawValue] }) else {
                takenRows = [:]
                return
            }
            for store in whole {
                try stores.remove(store)
                takenRows[store.rawValue] = nil
            }
            takenRows = [:]
        } catch {}
    }

    /// Whether the user wanted a copy of the wallet that was taken over.
    private static let copyWanted = "oldWalletCopyWanted"

    /// The old wallet goes once the new one has opened, in an engine after
    /// the one that took it over. The one in the iCloud Keychain stays: the
    /// user's other phones may still be using it.
    private func cleanUpWallet() {
        Task {
            let list: Listed = try await runtime.ask("old_wallet.list")
            try await wallet.read()
            guard let old = list.wallets.first(where: { $0.place == .device }),
                  old.address == wallet.accounts.first?.address else { return }
            if stores.defaults.bool(forKey: Self.copyWanted) {
                let copies = try await wallet.copies().copies
                if !copies.contains(where: { $0.is_this_wallets == true }) {
                    // It may ask for a face. The next unlock comes back to it.
                    guard !runtime.isAway else { return }
                    try await wallet.makeCopy()
                }
            }
            let _: CoreSession.Nothing = try await runtime.ask("old_wallet.delete", old)
            stores.defaults.removeObject(forKey: Self.copyWanted)
        }
    }
}

// MARK: - What it asks and is told

nonisolated private struct VaultStatus: Decodable { let exists, unlocked: Bool }

nonisolated private struct Listed: Decodable {
    struct Failed: Decodable {}

    let wallets: [OldWallet]
    let failed: [Failed]
}

nonisolated private struct Answer: Decodable {
    struct Left: Decodable {}

    let left: [Left]?
}

nonisolated private struct Status: Decodable { let taken: [String: Answer] }
nonisolated private struct Finish: Encodable { let without: [String] }

nonisolated private struct Take: Encodable {
    let store: String
    let from: Int
    let rows: [JSONValue]
    let last: Bool
    let same_phrase: Bool?
    let claims: String?
}
