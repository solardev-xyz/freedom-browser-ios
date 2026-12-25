import CryptoKit
import Foundation
@testable import Freedom
import Security
import Synchronization

/// The phrase of the tests, which everyone knows, and what follows from it.
nonisolated enum TestPhrase {
    static let words = Array(repeating: "abandon", count: 11).joined(separator: " ") + " about"
    static let address = "0x9858EfFD232B4033E47d90003D41EC34EcaEda94"
    static let second = "0x78839F6054d7ed13918bAe0473BA31b1Ca9D7265"
    static let node = "0x6Fac4D18c912343BF86fa7049364Dd4E424Ab9C0"
    static let radicleKey = Data(base64Encoded: "smLmL8alWP0EXKaN1wAOMKE19ni8CBaTXhPr5ql+FL0=")!
}

/// The wallet as the app kept it before the engine did: the phrase, sealed
/// with a key that lies beside it, both in the iCloud Keychain or both on the
/// phone. (The third way, with a key in the Secure Enclave, no version had.)
nonisolated enum OldVault: String {
    case cloudSynced = "cloud-synced", deviceBound = "device-bound"

    func keep(_ phrase: String) throws {
        let key = SymmetricKey(size: .bits256)
        let sealed = try AES.GCM.seal(
            JSONSerialization.data(withJSONObject: ["version": 1, "mnemonic": phrase]), using: key
        )
        for (account, data) in [
            ("dek", key.withUnsafeBytes { Data($0) }), ("blob", sealed.combined!), ("level", Data(rawValue.utf8)),
        ] {
            try Self.keep(data, as: account, of: "com.freedom.wallet", inCloud: self == .cloudSynced)
        }
    }

    /// The key of its Radicle node.
    static func keepRadicle(_ key: Data) throws {
        try keep(key, as: "radicle.node-key", of: "freedom.radicle", inCloud: false)
    }

    private static func keep(_ data: Data, as account: String, of service: String, inCloud: Bool) throws {
        let status = SecItemAdd([
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
            kSecValueData: data, kSecAttrSynchronizable: inCloud,
            kSecAttrAccessible: inCloud ? kSecAttrAccessibleWhenUnlocked : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ] as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}

/// A phone's owner who says yes to everything.
nonisolated final class Owner: DeviceOwner {
    private let passcode: Mutex<Bool>
    var hasPasscode: Bool {
        get { passcode.withLock { $0 } }
        set { passcode.withLock { $0 = newValue } }
    }
    private let reasons = Mutex<[String]>([])
    var confirmed: [String] { reasons.withLock { $0 } }

    init(hasPasscode: Bool) { passcode = Mutex(hasPasscode) }
    func confirm(_ reason: String) async throws { reasons.withLock { $0.append(reason) } }
}

/// The items of one service, and which of them are new since.
nonisolated struct Items: @unchecked Sendable {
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
