import secp256k1
import XCTest
@testable import Freedom

/// SWIP encryption-key extension: the spec's test vectors, and the input
/// rules for `swarm_deriveSharedSecrets`.
@MainActor
final class SwarmEncryptionKeyTests: XCTestCase {
    private let phrase = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private let generator = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    private let generatorUncompressed = "0479be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        + "483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8"
    private let twoG = "02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"

    private func privateKey(_ permissionKey: String) throws -> Data {
        try Mnemonic(phrase: phrase).hdKey().derive(.siteEncryptionKey(permissionKey: permissionKey)).privateKey
    }

    private func key(_ hex: String) throws -> secp256k1.KeyAgreement.PublicKey {
        try XCTUnwrap(SwarmEncryptionKey.parsePublicKey(hex))
    }

    func testThePathsMatchTheSpec() {
        let bzz = "bzz://" + String(repeating: "ab", count: 32)
        XCTAssertEqual(HDKey.Path.siteEncryptionKey(permissionKey: "myapp.eth").rawPath,
                       "m/44'/73407'/1359753964'/1747624480'/1277407076'")
        XCTAssertEqual(HDKey.Path.siteEncryptionKey(permissionKey: bzz).rawPath,
                       "m/44'/73407'/1301474304'/1411201871'/182715752'")
        XCTAssertEqual(HDKey.Path.siteEncryptionKey(permissionKey: "https://app.example.com").rawPath,
                       "m/44'/73407'/1369640046'/207123139'/853429575'")
    }

    func testThePublicKeysMatchTheSpec() throws {
        let bzz = "bzz://" + String(repeating: "ab", count: 32)
        XCTAssertEqual(try SwarmEncryptionKey.publicKeyHex(privateKey: privateKey("myapp.eth")),
                       "035d600fe9b13fb91f71e00fb423c133ab67e809999712b67149bc86287d271d7e")
        XCTAssertEqual(try SwarmEncryptionKey.publicKeyHex(privateKey: privateKey(bzz)),
                       "037e38bda264bdad75fcf121d79458bca61c730c19f70e21fc5898b0610d2d66a4")
        XCTAssertEqual(try SwarmEncryptionKey.publicKeyHex(privateKey: privateKey("https://app.example.com")),
                       "0392e199f2ba7b687eb98402bc1913fb0a5edd25f696df60c73962c9b1d13619b9")
    }

    func testTheSharedSecretsMatchTheSpec() throws {
        let secrets = try SwarmEncryptionKey.sharedSecrets(
            privateKey: privateKey("myapp.eth"), publicKeys: [key(generator), key(twoG)]
        )
        XCTAssertEqual(secrets, [
            "5d600fe9b13fb91f71e00fb423c133ab67e809999712b67149bc86287d271d7e",
            "ba6f305451ef361d0627ff26e3fb27703da0a4bb668143d8eb0c246baba3de29",
        ])
    }

    /// The other party, holding its own private key, computes the same value.
    func testBothSidesAgree() throws {
        let ours = try privateKey("myapp.eth")
        let peer = try secp256k1.KeyAgreement.PrivateKey()
        let peerPublic = peer.publicKey.dataRepresentation.web3.hexString.web3.noHexPrefix
        let mine = try SwarmEncryptionKey.sharedSecrets(privateKey: ours, publicKeys: [key(peerPublic)])[0]
        let ourPublic = try key(SwarmEncryptionKey.publicKeyHex(privateKey: ours))
        let theirs = try SwarmEncryptionKey.sharedSecrets(privateKey: peer.rawRepresentation, publicKeys: [ourPublic])[0]
        XCTAssertEqual(mine, theirs)
        XCTAssertEqual(mine.count, 64)
    }

    func testKeysAreAcceptedInEveryAllowedSpelling() throws {
        let ours = try privateKey("myapp.eth")
        let expected = "5d600fe9b13fb91f71e00fb423c133ab67e809999712b67149bc86287d271d7e"
        for spelling in [generator, "0x" + generator, generator.uppercased(), "0X" + generator.uppercased(), generatorUncompressed] {
            let secret = try SwarmEncryptionKey.sharedSecrets(privateKey: ours, publicKeys: [key(spelling)])[0]
            XCTAssertEqual(secret, expected, spelling)
        }
    }

    func testInvalidKeysAreRefused() {
        for bad: Any in [
            "02" + String(repeating: "00", count: 32),   // the spec's off-curve key
            "05" + String(repeating: "11", count: 32),
            String(generator.dropLast(2)),
            generator + "00",
            "zz" + String(generator.dropFirst(2)),
            42,
            NSNull(),
        ] {
            XCTAssertNil(SwarmEncryptionKey.parsePublicKey(bad), "\(bad)")
        }
    }
}
