import CoreKit
@testable import Freedom
import XCTest

/// A phone's wallet in the real engine, over this simulator's Keychain
/// (freedom-core's design 0019): what the engine puts there itself, since no
/// secret passes through Swift.
///
/// The Keychain is the app's, so a test looks only at items it has made and
/// leaves every other alone.
final class PhoneWalletTests: XCTestCase {
    private static let phrase = TestPhrase.words
    private static let address = TestPhrase.address

    func testAWalletOnAPhoneWithoutAPasscode() async throws {
        try await live(on: Owner(hasPasscode: false), copyIn: .device)
    }

    /// A simulator gives the key out without asking for a face. A phone asks,
    /// which only a person can try.
    func testAWalletThatFaceIDGuards() async throws {
        #if targetEnvironment(simulator)
        try await live(on: Owner(hasPasscode: true), copyIn: .icloud)
        #else
        throw XCTSkip("nobody here to show a face")
        #endif
    }

    private func profile(hasOldApp: Bool) throws -> CoreProfile {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "wallet-\(UUID().uuidString)", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return CoreProfile(root: folder, swarmFolder: folder.appending(path: "swarm"), hasOldApp: hasOldApp)
    }

    /// The wallet over a real engine on `profile`. The one before has to be
    /// `end`ed.
    private func wallet(_ profile: CoreProfile, _ owner: Owner) -> (wallet: PhoneWallet, runtime: CoreRuntime) {
        let door = EngineDoor()
        let runtime = CoreRuntime { _, events in
            try door.check()
            return try await CoreSession.open(profile, appVersion: "test", handlers: [:], events: events)
        }
        self.door = door
        return (PhoneWallet(runtime: runtime, owner: owner), runtime)
    }

    private var door = EngineDoor()

    private func end(_ runtime: CoreRuntime) async {
        let end = await door.shut(runtime)
        XCTAssertEqual(end, .closed)
    }

    /// Made with a copy, opened in a later run, deleted, made anew out of
    /// the copy, and the copy deleted.
    private func live(on owner: Owner, copyIn place: WalletCopy.Place) async throws {
        let profile = try profile(hasOldApp: false)
        let keys = Items("baby.freedom.keystore"), copies = Items("baby.freedom.wallet-copy")
        addTeardownBlock { copies.removeNew() }

        var (wallet, runtime) = wallet(profile, owner)
        XCTAssertEqual(wallet.state, .unknown)
        try await wallet.read()
        XCTAssertEqual(wallet.state, .none)
        // A copy of it that someone has made by hand would be this one's.
        for copy in try await wallet.copies().copies where copy.address == Self.address { try await wallet.delete(copy) }
        let confirmed = owner.confirmed.count
        let made = try await wallet.restore(phrase: Self.phrase, withCopy: true)
        XCTAssertEqual(made.address, Self.address)
        let copy = try XCTUnwrap(made.copy)
        XCTAssertEqual(copy.place, place)
        XCTAssertEqual(copy.address, Self.address)
        XCTAssertEqual(copy.madeAt.timeIntervalSinceNow, 0, accuracy: 60)
        XCTAssertEqual(wallet.state, .unlocked)
        XCTAssertEqual(wallet.isGuarded, owner.hasPasscode)
        XCTAssertEqual(wallet.accounts.map(\.address), [Self.address])
        XCTAssertEqual(wallet.activeAccount?.name, WalletAccount.defaultName(for: 0))

        // The wallet's, and the one that asks for nobody, which the nodes'
        // keys are under.
        let asking = keys.new().map { key in
            XCTAssertEqual(key[kSecAttrLabel] as? String, "Freedom key store")
            XCTAssertEqual(key[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertEqual(key[kSecAttrSynchronizable] as? Bool ?? false, false)
            return key[kSecAttrAccessControl].map { "\($0)" }?.contains("DeviceOwnerAuthentication") ?? false
        }
        XCTAssertEqual(asking.filter { $0 }.count, owner.hasPasscode ? 1 : 0)
        XCTAssertEqual(asking.filter { !$0 }.count, 1)
        var session = try await runtime.run().session
        let nodes = try await ask(session, "nodes.identities")
        XCTAssertEqual(nodes["swarm"]?["address"], .string("0x6Fac4D18c912343BF86fa7049364Dd4E424Ab9C0"))
        // One that this simulator has from the old app stays until the user
        // says otherwise.
        let hasOldNode = !Items("freedom.radicle").hadNone
        XCTAssertEqual(nodes["radicle"]?["from"], .string(hasOldNode ? "old_app" : "wallet"))
        let kept = try XCTUnwrap(copies.new().first)
        XCTAssertEqual(copies.new().count, 1)
        XCTAssertEqual(kept[kSecAttrAccount].map { "\($0)" }, copy.id)
        XCTAssertEqual(kept[kSecAttrLabel] as? String, "Freedom wallet backup")
        XCTAssertEqual(kept[kSecAttrSynchronizable] as? Bool ?? false, place == .icloud)
        XCTAssertEqual(
            kept[kSecAttrAccessible] as? String,
            (place == .icloud ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly) as String
        )
        await wallet.lock()
        XCTAssertEqual(wallet.state, .locked)
        XCTAssertEqual(wallet.accounts.map(\.address), [Self.address], "it shows while the wallet is locked")
        await end(runtime)

        (wallet, runtime) = self.wallet(profile, owner)
        try await wallet.read()
        XCTAssertEqual(wallet.state, .locked)
        session = try await runtime.run().session
        let same = try await ask(session, "nodes.identities")
        XCTAssertEqual(same, nodes)
        try await wallet.unlock()
        XCTAssertEqual(wallet.state, .unlocked)
        let words = try await wallet.phrase()
        XCTAssertEqual(words, Self.phrase.split(separator: " ").map(String.init))
        let key = try await wallet.privateKey(of: XCTUnwrap(wallet.activeAccount))
        XCTAssertEqual(key, "0x1ab42cc412b618bdea3a599e3c9bae199ebf030895b039e9db1e30dafb12b727")
        var shown = try await wallet.copies()
        XCTAssertEqual(shown.copies.first { $0.id == copy.id }?.is_this_wallets, true)

        try await wallet.delete()
        XCTAssertEqual(wallet.state, .none)
        XCTAssertEqual(wallet.accounts, [])
        try await isGone(keys)
        let own = try await ask(session, "nodes.identities")
        XCTAssertEqual(own["swarm"]?["from"], .string("own"))
        XCTAssertEqual(own["radicle"]?["from"], .string(hasOldNode ? "old_app" : "own"))
        shown = try await wallet.copies()
        XCTAssertEqual(shown.copies.first { $0.id == copy.id }?.is_this_wallets, false)

        let back = try await wallet.restore(copy)
        XCTAssertEqual(back.address, Self.address)
        XCTAssertEqual(back.copy?.id, copy.id)
        XCTAssertEqual(copies.new().count, 1)

        try await wallet.delete(copy)
        XCTAssertEqual(copies.new().count, 0)
        shown = try await wallet.copies()
        XCTAssertNil(shown.copies.first { $0.id == copy.id })
        let another = try await wallet.makeCopy()
        XCTAssertEqual(another.address, Self.address)
        XCTAssertEqual(copies.new().count, 1)
        try await wallet.delete()
        try await isGone(keys)
        await end(runtime)
        // The app confirms by itself what no key of the wallet's guards.
        XCTAssertEqual(
            Array(owner.confirmed.dropFirst(confirmed)), owner.hasPasscode ? ["Restore your wallet", "Delete the backup"] : []
        )
    }

    /// The list as the user arranges it.
    func testAccounts() async throws {
        let profile = try profile(hasOldApp: false)
        let (wallet, runtime) = wallet(profile, Owner(hasPasscode: false))
        _ = try await wallet.restore(phrase: Self.phrase, withCopy: false)
        try await wallet.addAccount()
        try await wallet.addAccount(named: "  Savings ")
        XCTAssertEqual(wallet.accounts.map(\.name), ["Main Wallet", "Wallet 2", "Savings"])
        XCTAssertEqual(wallet.accounts[1].address, "0x78839F6054d7ed13918bAe0473BA31b1Ca9D7265")
        XCTAssertEqual(wallet.activeIndex, 2)
        try await wallet.rename(wallet.accounts[1], to: " ")
        try await wallet.rename(wallet.accounts[2], to: "Holidays")
        try await wallet.move(fromOffsets: [2], toOffset: 0)
        XCTAssertEqual(wallet.accounts.map(\.name), ["Main Wallet", "Holidays", "Wallet 2"])
        try await wallet.hide(wallet.accounts[1])
        XCTAssertEqual(wallet.activeIndex, 0)
        XCTAssertEqual(wallet.visibleAccounts.map(\.index), [0, 1])
        XCTAssertEqual(wallet.hiddenAccounts.map(\.index), [2])
        try await wallet.addAccount()
        XCTAssertEqual(wallet.activeAccount?.index, 3, "a hidden one's number is taken")
        try await wallet.show(wallet.hiddenAccounts[0])
        XCTAssertEqual(wallet.hiddenAccounts, [])
        await wallet.lock()
        XCTAssertEqual(wallet.state, .locked)
        try await wallet.rename(wallet.accounts[0], to: "Everyday")
        XCTAssertEqual(wallet.state, .locked, "a name needs no phrase")
        try await wallet.addAccount()
        XCTAssertEqual(wallet.state, .unlocked)
        XCTAssertEqual(wallet.accounts.last?.index, 4)
        XCTAssertEqual(wallet.accounts.first?.name, "Everyday")
        try await wallet.delete()
        await end(runtime)
    }

    /// iOS lets the app go on after a long while: the wallet is locked.
    func testAWalletIsLockedWhileTheAppIsAway() async throws {
        let profile = try profile(hasOldApp: false)
        let (wallet, runtime) = wallet(profile, Owner(hasPasscode: false))
        _ = try await wallet.restore(phrase: Self.phrase, withCopy: false)
        runtime.left()
        runtime.returned()
        try await wallet.read()
        XCTAssertEqual(wallet.state, .unlocked)
        runtime.left(at: .now - 6 * 60)
        for _ in 0..<100 where wallet.state == .unlocked { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(wallet.state, .locked)
        runtime.returned()
        try await wallet.delete()
        await end(runtime)
    }

    private func ask(_ core: CoreSession, _ method: String, _ params: [String: JSONValue] = [:]) async throws -> JSONValue {
        do {
            return try await core.request(method, JSONValue.object(params), deadline: .vault)
        } catch let error as CoreError {
            XCTFail("\(method): \(error.code) \(error.details(JSONValue.self).map(String.init(describing:)) ?? "")")
            throw error
        }
    }

    /// The engine removes a key after it has answered.
    private func isGone(_ keys: Items) async throws {
        for _ in 0..<100 where !keys.new().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(keys.new().count, 0)
    }
}
