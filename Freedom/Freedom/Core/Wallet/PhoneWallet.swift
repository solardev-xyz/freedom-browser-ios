import CoreKit
import SwiftUI

/// One of the wallet's accounts: a key with a number of its own under the
/// recovery phrase. A number is never given to another account, so one the
/// user is done with is hidden.
nonisolated struct WalletAccount: Decodable, Identifiable, Equatable, Sendable {
    let index: Int
    let name: String
    let address: String
    let hidden: Bool

    var id: Int { index }
    var isMain: Bool { index == 0 }

    static func defaultName(for index: Int) -> String {
        index == 0 ? "Main Wallet" : "Wallet \(index + 1)"
    }

    private enum Keys: CodingKey { case index, name, address, hidden }

    init(from decoder: Decoder) throws {
        let members = try decoder.container(keyedBy: Keys.self)
        index = try members.decode(Int.self, forKey: .index)
        name = try members.decode(String.self, forKey: .name)
        address = try members.decode(String.self, forKey: .address)
        hidden = try members.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
    }
}

/// A backup copy of a wallet in the Keychain. Its phrase stays there.
nonisolated struct WalletCopy: Decodable, Identifiable, Equatable, Sendable {
    /// The iCloud Keychain, or this phone alone where it has no passcode.
    enum Place: String, Codable, Sendable { case icloud, device }

    let id: String
    let place: Place
    let address: String
    let made_at_ms: Int
    /// Nil where nothing says whose the wallet on this phone is.
    let is_this_wallets: Bool?

    var madeAt: Date { Date(timeIntervalSince1970: Double(made_at_ms) / 1000) }
}

/// The wallet on this phone, as the engine has it (freedom-core's design
/// 0019). No key comes here, nor the recovery phrase but for the two screens
/// that show it.
@MainActor
@Observable
final class PhoneWallet: CoreListener {
    enum State: Equatable {
        /// The engine hasn't said, or can't.
        case unknown
        case none
        case locked
        case unlocked
    }

    private(set) var state = State.unknown
    /// Whether iOS asks for a face or the passcode before it gives the
    /// wallet's key out. It doesn't for a wallet that was made on a phone
    /// without a passcode.
    private(set) var isGuarded = true
    /// In the user's order, the main one first.
    private(set) var accounts: [WalletAccount] = []
    private(set) var activeIndex = 0
    /// The wallet's file is here and its key isn't: the phone was set up
    /// from a backup. An unlock finds that out.
    private(set) var hasLostItsKey = false

    var visibleAccounts: [WalletAccount] { accounts.filter { !$0.hidden } }
    var hiddenAccounts: [WalletAccount] { accounts.filter(\.hidden) }
    var activeAccount: WalletAccount? { accounts.first { $0.index == activeIndex } }

    @ObservationIgnored private let runtime: CoreRuntime
    @ObservationIgnored private let owner: any DeviceOwner
    /// The vault's file, by which a request says which wallet it means.
    @ObservationIgnored private var fingerprint: String?
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(runtime: CoreRuntime, owner: any DeviceOwner = PhoneOwner()) {
        self.runtime = runtime
        self.owner = owner
        runtime.add(self)
    }

    // MARK: - What the engine has

    func began(_ run: CoreRuntime.Run) { readAgain() }

    func heard(_ event: CoreEvent) {
        switch event.name {
        case "vault.locked", "vault.unlocked": readAgain()
        default: break
        }
    }

    func ended(_ end: CoreEnd) {
        if state == .unlocked { state = .locked }
        // The app didn't want that, and nobody else may ask for the next one.
        if end != .closed { readAgain() }
    }

    private func readAgain() { Task { try? await read() } }

    /// Whether there is anything a key could ask the user for.
    var hasPasscode: Bool { owner.hasPasscode }

    /// Asks for all there is to show. Whoever comes meanwhile waits for one
    /// that begins after this.
    func read() async throws {
        let before = reading
        let task = Task { () throws -> Void in
            await before?.value
            try await self.readNow()
        }
        reading = Task { _ = await task.result }
        try await task.value
    }

    private func readNow() async throws {
        do {
            let run = try await runtime.run()
            let status: Status = try await runtime.ask("vault.status")
            let quick: QuickStatus = try await runtime.ask("quick_unlock.status")
            var list = List(wallets: []), active = Active(index: 0)
            // The accounts of the app before the engine aren't there yet.
            if status.exists, run.oldApp == .done {
                list = try await runtime.ask("accounts.list")
                active = try await runtime.ask("accounts.active")
            }
            if status.fingerprint != fingerprint { hasLostItsKey = false }
            fingerprint = status.fingerprint
            isGuarded = quick.policy != "unattended"
            accounts = list.wallets
            activeIndex = active.index
            state = !status.exists ? .none : status.unlocked ? .unlocked : .locked
        } catch {
            state = .unknown
            throw error
        }
    }

    // MARK: - Open and closed

    /// iOS asks for a face or the passcode.
    func unlock() async throws {
        try await confirmUnguarded("Unlock your wallet")
        do {
            let _: Opened = try await runtime.ask("quick_unlock.unlock")
        } catch let error as CoreError where error.isMissingKey {
            hasLostItsKey = true
            throw error
        }
        try await read()
    }

    func lock() async {
        let _: CoreSession.Nothing? = try? await runtime.ask("vault.lock")
        try? await read()
    }

    /// The user is at it. A wallet nobody uses is locked after a while.
    func touch() {
        guard state == .unlocked else { return }
        Task { let _: CoreSession.Nothing = try await runtime.ask("vault.touch") }
    }

    // MARK: - Making one

    /// What a new wallet begins with.
    struct Made {
        let address: String
        /// Nil if none was wanted, or if it is gone already: another device
        /// can delete it at any time.
        let copy: WalletCopy?
    }

    /// A new phrase, which nobody has seen. Without a copy it is nowhere
    /// else, so the user has to write it down.
    func create(withCopy: Bool) async throws -> Made {
        try await make("vault.create", Making(words: 24, policy: policy, copy: withCopy))
    }

    /// The main account's address under a phrase. Nothing of it is kept.
    func address(ofPhrase phrase: String) async throws -> String {
        let seen: Seen = try await runtime.ask(
            "keys.preview_import", Seeing(mnemonic_b64: Data(phrase.utf8).base64EncodedString()), deadline: .immediate
        )
        return seen.address
    }

    func restore(phrase: String, withCopy: Bool) async throws -> Made {
        try await make("vault.import", Making(
            mnemonic_b64: Data(phrase.utf8).base64EncodedString(), policy: policy, copy: withCopy
        ))
    }

    func restore(_ copy: WalletCopy) async throws -> Made {
        if owner.hasPasscode { try await owner.confirm("Restore your wallet") }
        return try await make("vault.import", Making(from_copy: .init(copy), policy: policy))
    }

    /// The same wallet once more, after `hasLostItsKey`, from its phrase. It
    /// keeps its names and accounts.
    func recover(phrase: String, withCopy: Bool) async throws -> Made {
        try await make("vault.recover", Making(
            fingerprint: fingerprint, mnemonic_b64: Data(phrase.utf8).base64EncodedString(),
            policy: policy, copy: withCopy
        ))
    }

    func recover(_ copy: WalletCopy) async throws -> Made {
        if owner.hasPasscode { try await owner.confirm("Restore your wallet") }
        return try await make("vault.recover", Making(fingerprint: fingerprint, from_copy: .init(copy), policy: policy))
    }

    /// The wallet of the app before the engine. See `OldAppImport`.
    /// `recovers`: it is the one here, after `hasLostItsKey`.
    func takeOver(_ old: OldWallet, withCopy: Bool, recovers: Bool = false) async throws -> Made {
        // One that is in the iCloud Keychain is guarded there too.
        let policy = old.place == .icloud ? "user_presence" : policy
        return try await make(recovers ? "vault.recover" : "vault.import", Making(
            fingerprint: recovers ? fingerprint : nil, from_old: old, policy: policy, copy: withCopy
        ))
    }

    private func make(_ method: String, _ making: Making) async throws -> Made {
        let made: Opened = try await change(method, making)
        // It wasn't surely written. An unlock puts that right, or says that
        // it can't.
        if made.durable == false { try await unlock() }
        return Made(address: made.addresses.user_wallet, copy: made.copy)
    }

    /// The key can ask for the user only where there is something to ask.
    private var policy: String { owner.hasPasscode ? "user_presence" : "unattended" }

    // MARK: - Ending one

    /// Takes the wallet off this phone. Its copy stays, for the other answer
    /// would delete it on all of the user's devices.
    func delete() async throws {
        try await confirmUnguarded("Delete the wallet from this phone")
        let done: Done = try await change("quick_unlock.delete", Ending(fingerprint: fingerprint))
        if done.durable == false { try await settle() }
    }

    /// Takes off what is left of a wallet that has lost its key.
    /// `node` is the user's answer about a Swarm identity that nobody can
    /// say the owner of: see `CoreError.unownedNode`.
    func discard(node: (address: String, isKept: Bool)? = nil) async throws {
        if owner.hasPasscode { try await owner.confirm("Remove the wallet from this phone") }
        let identity = node.map { Ending.Identity(address: $0.address, delete: !$0.isKept) }
        let done: Done = try await change("vault.discard", Ending(fingerprint: fingerprint, identity: identity))
        if done.durable == false { try await settle() }
    }

    // MARK: - What the user writes down

    /// iOS asks each time, also while the wallet is open.
    func phrase() async throws -> [String] {
        try await confirmUnguarded("Show your recovery phrase")
        let exported: Phrase = try await runtime.ask("quick_unlock.export_mnemonic")
        guard let words = Data(base64Encoded: exported.mnemonic_b64) else { throw CoreEnd.protocolError }
        return String(decoding: words, as: UTF8.self).split(separator: " ").map(String.init)
    }

    /// An account's key, for the "import private key" of another wallet.
    func privateKey(of account: WalletAccount) async throws -> String {
        try await confirmUnguarded("Show the private key")
        let exported: PrivateKey = try await runtime.ask("quick_unlock.export_private_key", Numbered(account: account.index))
        return exported.private_key_hex
    }

    // MARK: - Copies

    struct Copies {
        var copies: [WalletCopy] = []
        /// What the app before the engine left in the Keychain. iCloud may
        /// bring it at any time. Until the import is done it is that one's.
        var old: [OldWallet] = []
        /// How many there are that this version can't read.
        var unread = 0

        /// Whether one of them brings back the wallet of `account`, its first.
        func canRestore(_ account: WalletAccount?) -> Bool {
            copies.contains { $0.is_this_wallets == true } || old.contains { $0.address == account?.address }
        }

        /// Those of the old ones that aren't among the copies too.
        var onlyOld: [OldWallet] { old.filter { old in !copies.contains { $0.address == old.address } } }
    }

    func copies() async throws -> Copies {
        var found = Copies()
        if try await runtime.run().oldApp == .done {
            let left: OldOnes = try await runtime.ask("old_wallet.list")
            (found.old, found.unread) = (left.wallets, left.failed.count)
        }
        var after: Listed.Last?
        repeat {
            let page: Listed = try await runtime.ask("wallet_copy.list", After(after: after))
            found.copies += page.copies
            found.unread += page.failed.count
            after = page.next
        } while after != nil
        return found
    }

    @discardableResult
    func makeCopy() async throws -> WalletCopy {
        try await confirmUnguarded("Back up your wallet")
        let made: MadeCopy = try await runtime.ask("wallet_copy.make")
        return made.copy
    }

    /// One in the iCloud Keychain is gone from all of the user's devices.
    func delete(_ copy: WalletCopy) async throws {
        if owner.hasPasscode { try await owner.confirm("Delete the backup") }
        let _: Done = try await runtime.ask("wallet_copy.delete", CopyName(copy, address: copy.address))
    }

    /// One in the iCloud Keychain is the wallet of each phone that still has
    /// the app before the engine.
    func delete(_ old: OldWallet) async throws {
        if owner.hasPasscode { try await owner.confirm("Delete the old wallet") }
        let _: CoreSession.Nothing = try await runtime.ask("old_wallet.delete", old)
    }

    // MARK: - Accounts

    /// A new account is the active one. Its address comes from the phrase, so
    /// the wallet is opened for it.
    func addAccount(named name: String = "") async throws {
        if state != .unlocked { try await unlock() }
        let name = name.trimmingCharacters(in: .whitespaces)
        let next = (accounts.map(\.index).max() ?? -1) + 1
        let added: Added = try await runtime.ask(
            "accounts.add_mnemonic", Naming(name: name.isEmpty ? WalletAccount.defaultName(for: next) : name)
        )
        try await activate(added.wallet.index)
    }

    func rename(_ account: WalletAccount, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespaces)
        try await changeAccounts(
            "accounts.rename",
            Naming(index: account.index, name: name.isEmpty ? WalletAccount.defaultName(for: account.index) : name)
        )
    }

    func activate(_ index: Int) async throws {
        try await changeAccounts("accounts.set_active", Numbered(index: index))
    }

    /// Its sites are disconnected. The main account can't be hidden, and
    /// takes over from the active one.
    func hide(_ account: WalletAccount) async throws {
        if account.index == activeIndex { try await activate(0) }
        try await changeAccounts("accounts.set_hidden", Hiding(index: account.index, hidden: true))
    }

    func show(_ account: WalletAccount) async throws {
        try await changeAccounts("accounts.set_hidden", Hiding(index: account.index, hidden: false))
    }

    /// The visible ones, as a list reports a move. The main one stays first.
    func move(fromOffsets source: IndexSet, toOffset target: Int) async throws {
        var visible = visibleAccounts
        visible.move(fromOffsets: source, toOffset: target)
        let order = (visible + hiddenAccounts).map(\.index)
        try await changeAccounts("accounts.reorder", Order(indices: [0] + order.filter { $0 != 0 }))
    }

    private func changeAccounts(_ method: String, _ params: some Encodable & Sendable) async throws {
        let _: CoreSession.Nothing = try await runtime.ask(method, params)
        try await read()
    }

    // MARK: - Asking

    /// The phone has a passcode by now, and the wallet's key asks for none.
    private func confirmUnguarded(_ reason: String) async throws {
        if !isGuarded, owner.hasPasscode { try await owner.confirm(reason) }
    }

    /// A change of the vault. Whatever becomes of it, what is shown is what
    /// is there after it.
    private func change<Answer: Decodable & Sendable>(
        _ method: String, _ params: some Encodable & Sendable
    ) async throws -> Answer {
        do {
            let answer: Answer = try await runtime.ask(method, params)
            try await read()
            return answer
        } catch let error as CoreError where error.code != CoreError.stateUnknown {
            try? await read()
            throw error
        } catch {
            // Nobody knows whether it was done.
            try? await settle()
            throw error
        }
    }

    /// Has the engine finish what a write left, and look again.
    private func settle() async throws {
        let _: Status = try await runtime.ask("vault.refresh")
        try await read()
    }
}

// MARK: - Errors

nonisolated extension CoreError {
    private struct Reason: Decodable { let reason: String? }
    private struct Unowned: Decodable { let identity: String? }

    /// The key a wallet is under isn't on this phone.
    var isMissingKey: Bool {
        code == "key_store_unavailable" && details(Reason.self)?.reason == "not_found" || code == "not_found"
    }

    /// `vault.discard` can't say whether this Swarm identity was the
    /// wallet's, and asks.
    var unownedNode: String? { code == "other_wallet" ? details(Unowned.self)?.identity : nil }
}

// MARK: - What it asks and is told

nonisolated private struct Status: Decodable {
    let exists, unlocked: Bool
    let fingerprint: String?
}

nonisolated private struct QuickStatus: Decodable { let policy: String? }
nonisolated private struct List: Decodable { let wallets: [WalletAccount] }
nonisolated private struct Active: Decodable { let index: Int }

nonisolated private struct Opened: Decodable {
    struct Addresses: Decodable { let user_wallet: String }

    let addresses: Addresses
    let copy: WalletCopy?
    let durable: Bool?
}

nonisolated private struct Seeing: Encodable { let mnemonic_b64: String }
nonisolated private struct Seen: Decodable { let address: String }
nonisolated private struct Done: Decodable { let durable: Bool? }

nonisolated private struct Making: Encodable {
    var fingerprint: String?
    var words: Int?
    var mnemonic_b64: String?
    var from_copy: CopyName?
    var from_old: OldWallet?
    let policy: String
    var copy: Bool?
}

nonisolated private struct CopyName: Encodable {
    let id: String
    let place: WalletCopy.Place
    let address: String?

    init(_ copy: WalletCopy, address: String? = nil) {
        (id, place, self.address) = (copy.id, copy.place, address)
    }
}

nonisolated private struct Ending: Encodable {
    struct Identity: Encodable { let address: String; let delete: Bool }

    let fingerprint: String?
    var identity: Identity?
}

nonisolated private struct Phrase: Decodable { let mnemonic_b64: String }
nonisolated private struct PrivateKey: Decodable { let private_key_hex: String }
nonisolated private struct MadeCopy: Decodable { let copy: WalletCopy }

nonisolated private struct Listed: Decodable {
    struct Last: Codable { let place: WalletCopy.Place; let id: String }
    struct Failed: Decodable {}

    let copies: [WalletCopy]
    let failed: [Failed]
    let next: Last?
}

nonisolated private struct OldOnes: Decodable {
    let wallets: [OldWallet]
    let failed: [Listed.Failed]
}

nonisolated private struct After: Encodable { let after: Listed.Last? }
nonisolated private struct Added: Decodable { let wallet: Active }
nonisolated private struct Naming: Encodable { var index: Int?; let name: String }
nonisolated private struct Hiding: Encodable { let index: Int; let hidden: Bool }
nonisolated private struct Order: Encodable { let indices: [Int] }

nonisolated private struct Numbered: Codable {
    var index: Int?
    var account: Int?
}
