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

/// A phone with a passcode, for the old app's code.
struct Passcode: BiometricPrompter {
    func canPrompt() -> Bool { true }
    func prompt(reason: String) async throws {}
}

/// A phone's owner who says yes to everything.
nonisolated final class Owner: DeviceOwner {
    let hasPasscode: Bool
    private let reasons = Mutex<[String]>([])
    var confirmed: [String] { reasons.withLock { $0 } }

    init(hasPasscode: Bool) { self.hasPasscode = hasPasscode }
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
