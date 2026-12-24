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
    private static let phrase = Array(repeating: "abandon", count: 11).joined(separator: " ") + " about"
    /// The one that is derived from the phrase.
    private static let radicleKey = "smLmL8alWP0EXKaN1wAOMKE19ni8CBaTXhPr5ql+FL0="
    private static let address = JSONValue.string("0x9858EfFD232B4033E47d90003D41EC34EcaEda94")

    func testAWalletOnAPhoneWithoutAPasscode() async throws {
        try await live(under: "unattended", copyIn: "device")
    }

    /// A simulator gives the key out without asking for a face. A phone asks,
    /// which only a person can try.
    func testAWalletThatFaceIDGuards() async throws {
        #if targetEnvironment(simulator)
        try await live(under: "user_presence", copyIn: "icloud")
        #else
        throw XCTSkip("nobody here to show a face")
        #endif
    }

    /// What a phone has that comes from the app before the engine (design
    /// 0021), written by that app's own code: the engine finds the wallet,
    /// makes it its own, and the next engine opens it before the old one goes.
    func testAWalletOfTheAppBeforeTheEngine() async throws {
        let old = Items("com.freedom.wallet"), radicle = Items("freedom.radicle")
        try XCTSkipUnless(old.hadNone && radicle.hadNone, "this simulator has a wallet of its own")
        addTeardownBlock {
            old.removeNew()
            radicle.removeNew()
        }
        #if targetEnvironment(simulator)
        try await takeOver(preferred: .cloudSynced, from: "icloud", under: "user_presence", old, radicle)
        #endif
        try await takeOver(preferred: .deviceBound, from: "device", under: "unattended", old, radicle)
    }

    private func takeOver(
        preferred level: VaultSecurityLevel, from place: String, under policy: String, _ old: Items, _ radicle: Items
    ) async throws {
        let vault = VaultCrypto(preferred: level, prompter: Passcode())
        XCTAssertEqual(try vault.store(mnemonic: Mnemonic(phrase: Self.phrase)), level)
        try RadicleIdentityStore.shared.save(XCTUnwrap(Data(base64Encoded: Self.radicleKey)))
        let profile = try profile(hasOldApp: true)
        let keys = Items("baby.freedom.keystore"), copies = Items("baby.freedom.wallet-copy")
        addTeardownBlock { copies.removeNew() }

        var core = try await CoreSession.open(profile, appVersion: "test", handlers: [:])
        let wallet = JSONValue.object(["place": .string(place), "address": Self.address])
        let nothing = JSONValue.object(["wallets": .array([]), "failed": .array([])])
        var found = try await ask(core, "old_wallet.list")
        XCTAssertEqual(found, .object(["wallets": .array([wallet]), "failed": .array([])]))
        let before = try await ask(core, "nodes.identities")
        XCTAssertEqual(before["radicle"]?["from"], .string("old_app"))

        let made = try await ask(core, "vault.import", ["from_old": wallet, "policy": .string(policy), "copy": .bool(true)])
        XCTAssertEqual(made["addresses"]?["user_wallet"], Self.address)
        XCTAssertEqual(made["copy"]?["place"], .string(place))
        let after = try await ask(core, "nodes.identities")
        XCTAssertEqual(after["radicle"]?["from"], .string("wallet"))
        XCTAssertEqual(after["radicle"]?["did"], before["radicle"]?["did"])
        XCTAssertEqual(radicle.new().count, 0)
        XCTAssertEqual(old.new().count, 3)
        let finished = try await ask(core, "old_app.finish", ["without": .array([])])
        XCTAssertEqual(finished["state"], .string("taken"))
        var end = await core.close()
        XCTAssertEqual(end, .closed)

        core = try await CoreSession.open(profile, appVersion: "test", handlers: [:])
        let status = try await ask(core, "old_app.status")
        XCTAssertEqual(status["state"], .string("done"))
        let opened = try await ask(core, "quick_unlock.unlock")
        XCTAssertEqual(opened["addresses"]?["user_wallet"], Self.address)
        _ = try await ask(core, "old_wallet.delete", ["place": .string(place), "address": Self.address])
        XCTAssertEqual(old.new().count, 0)
        found = try await ask(core, "old_wallet.list")
        XCTAssertEqual(found, nothing)
        try await delete(core)
        try await isGone(keys)
        end = await core.close()
        XCTAssertEqual(end, .closed)
        copies.removeNew()
    }

    private func profile(hasOldApp: Bool) throws -> CoreProfile {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "wallet-\(UUID().uuidString)", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return CoreProfile(root: folder, swarmFolder: folder.appending(path: "swarm"), hasOldApp: hasOldApp)
    }

    /// Made with a copy, opened in a later run, deleted, made anew out of
    /// the copy, and the copy deleted.
    private func live(under policy: String, copyIn place: String) async throws {
        let profile = try profile(hasOldApp: false)
        let keys = Items("baby.freedom.keystore"), copies = Items("baby.freedom.wallet-copy")

        var core = try await CoreSession.open(profile, appVersion: "test", handlers: [:])
        let words = Data(Self.phrase.utf8).base64EncodedString()
        let made = try await ask(core, "vault.import", [
            "mnemonic_b64": .string(words), "policy": .string(policy), "copy": .bool(true),
        ])
        XCTAssertEqual(made["addresses"]?["user_wallet"], Self.address)
        let copy = try XCTUnwrap(made["copy"])
        addTeardownBlock { copies.removeNew() }
        XCTAssertEqual(copy["place"], .string(place))
        XCTAssertEqual(copy["address"], Self.address)

        // The wallet's, and the one that asks for nobody, which the nodes'
        // keys are under.
        let asking = keys.new().map { key in
            XCTAssertEqual(key[kSecAttrLabel] as? String, "Freedom key store")
            XCTAssertEqual(key[kSecAttrAccessible] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertEqual(key[kSecAttrSynchronizable] as? Bool ?? false, false)
            return key[kSecAttrAccessControl].map { "\($0)" }?.contains("DeviceOwnerAuthentication") ?? false
        }
        XCTAssertEqual(asking.filter { $0 }.count, policy == "user_presence" ? 1 : 0)
        XCTAssertEqual(asking.filter { !$0 }.count, 1)
        let nodes = try await ask(core, "nodes.identities")
        XCTAssertEqual(nodes["swarm"]?["address"], .string("0x6Fac4D18c912343BF86fa7049364Dd4E424Ab9C0"))
        XCTAssertEqual(nodes["radicle"]?["from"], .string("wallet"))
        let kept = try XCTUnwrap(copies.new().first)
        XCTAssertEqual(copies.new().count, 1)
        XCTAssertEqual(kept[kSecAttrAccount].map { .string("\($0)") }, copy["id"])
        XCTAssertEqual(kept[kSecAttrLabel] as? String, "Freedom wallet backup")
        XCTAssertEqual(kept[kSecAttrSynchronizable] as? Bool ?? false, place == "icloud")
        XCTAssertEqual(
            kept[kSecAttrAccessible] as? String,
            (place == "icloud" ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly) as String
        )
        var end = await core.close()
        XCTAssertEqual(end, .closed)

        core = try await CoreSession.open(profile, appVersion: "test", handlers: [:])
        let same = try await ask(core, "nodes.identities")
        XCTAssertEqual(same, nodes)
        let opened = try await ask(core, "quick_unlock.unlock")
        XCTAssertEqual(opened["addresses"]?["user_wallet"], Self.address)
        let exported = try await ask(core, "quick_unlock.export_mnemonic")
        XCTAssertEqual(exported["mnemonic_b64"], .string(words))
        let shown = try await listed(core, copy)
        XCTAssertEqual(shown?["is_this_wallets"], .bool(true))

        try await delete(core)
        try await isGone(keys)
        let own = try await ask(core, "nodes.identities")
        XCTAssertEqual(own["swarm"]?["from"], .string("own"))
        XCTAssertEqual(own["radicle"]?["from"], .string("own"))
        let left = try await listed(core, copy)
        XCTAssertEqual(left?["is_this_wallets"], .bool(false))

        let name = ["id": copy["id"] ?? .null, "place": copy["place"] ?? .null]
        let back = try await ask(core, "vault.import", ["from_copy": .object(name), "policy": .string(policy)])
        XCTAssertEqual(back["addresses"]?["user_wallet"], Self.address)
        XCTAssertEqual(back["copy"], copy)
        XCTAssertEqual(copies.new().count, 1)

        _ = try await ask(core, "wallet_copy.delete", name.merging(["address": Self.address]) { $1 })
        XCTAssertEqual(copies.new().count, 0)
        let gone = try await listed(core, copy)
        XCTAssertNil(gone)
        try await delete(core)
        try await isGone(keys)
        end = await core.close()
        XCTAssertEqual(end, .closed)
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

    private func listed(_ core: CoreSession, _ copy: JSONValue) async throws -> JSONValue? {
        let list = try await ask(core, "wallet_copy.list")
        guard case .array(let copies) = list["copies"] else { return nil }
        return copies.first { $0["id"] == copy["id"] }
    }

    private func delete(_ core: CoreSession) async throws {
        let status = try await ask(core, "vault.status")
        _ = try await ask(core, "quick_unlock.delete", ["fingerprint": status["fingerprint"] ?? .null])
        let after = try await ask(core, "vault.status")
        XCTAssertEqual(after["exists"], .bool(false))
    }
}

/// A phone with a passcode, for the old app's code.
private struct Passcode: BiometricPrompter {
    func canPrompt() -> Bool { true }
    func prompt(reason: String) async throws {}
}

private extension JSONValue {
    subscript(_ name: String) -> JSONValue? {
        guard case .object(let members) = self else { return nil }
        return members[name]
    }
}

/// The items of one service, and which of them are new since.
private nonisolated struct Items: @unchecked Sendable {
    let service: String
    private var old: Set<String> = []

    init(_ service: String) {
        self.service = service
        old = Set(all().compactMap { $0[kSecAttrAccount] as? String })
    }

    var hadNone: Bool { old.isEmpty }

    func new() -> [[CFString: Any]] {
        all().filter { ($0[kSecAttrAccount] as? String).map { !old.contains($0) } ?? true }
    }

    func removeNew() {
        for item in new() {
            guard let account = item[kSecAttrAccount] else { continue }
            SecItemDelete([
                kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                kSecAttrSynchronizable: kSecAttrSynchronizableAny,
            ] as CFDictionary)
        }
    }

    private func all() -> [[CFString: Any]] {
        var found: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnAttributes: true, kSecAttrSynchronizable: kSecAttrSynchronizableAny,
        ] as CFDictionary, &found)
        return status == errSecSuccess ? found as? [[CFString: Any]] ?? [] : []
    }
}
