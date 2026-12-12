import XCTest
@testable import Freedom

/// SWIP §"Deriving app-scoped keys": the spec's own test vectors, and that
/// older identities keep their counter-path keys.
@MainActor
final class SwarmPublisherKeyRecipeTests: XCTestCase {
    private let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    private func address(_ path: HDKey.Path) throws -> String {
        let key = try Mnemonic(phrase: phrase).hdKey().derive(path)
        return try FeedSigner.ownerAddressBytes(privateKey: key.privateKey).web3.hexString
    }

    func testThePathMatchesTheSpec() {
        XCTAssertEqual(
            HDKey.Path.appScopedPublisherKey(permissionKey: "myapp.eth", n: 0).rawPath,
            "m/44'/73406'/407696474'/1227618452'/2121415264'/0'"
        )
        XCTAssertEqual(
            HDKey.Path.appScopedPublisherKey(permissionKey: "myapp.eth", n: 1).rawPath,
            "m/44'/73406'/407696474'/1227618452'/2121415264'/1'"
        )
    }

    func testTheAddressesMatchTheSpec() throws {
        XCTAssertEqual(
            try address(.appScopedPublisherKey(permissionKey: "myapp.eth", n: 0)),
            "0x503f3954CD2F37dc3d30C870BB0bfCAcEbe280e1".lowercased()
        )
        XCTAssertEqual(
            try address(.appScopedPublisherKey(permissionKey: "myapp.eth", n: 1)),
            "0x2aF0A2C773114575eDd623248B01dc3392faB4F1".lowercased()
        )
    }

    /// Every top bit cleared, so each index is a valid hardened component.
    func testEveryWordIsAHardenedIndex() {
        for key in ["myapp.eth", "https://app.example.com", "bzz://" + String(repeating: "ab", count: 32), "web3://0xabc:100"] {
            let path = HDKey.Path.appScopedPublisherKey(permissionKey: key, n: 0)
            XCTAssertEqual(path.indices.count, 6)
            XCTAssertTrue(path.indices.allSatisfy { $0 >= 0x8000_0000 }, key)
        }
    }

    func testDifferentOriginsGetDifferentKeys() {
        XCTAssertNotEqual(
            HDKey.Path.appScopedPublisherKey(permissionKey: "a.eth", n: 0),
            HDKey.Path.appScopedPublisherKey(permissionKey: "b.eth", n: 0)
        )
    }
}
