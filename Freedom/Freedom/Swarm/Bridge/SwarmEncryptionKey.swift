import Foundation
import secp256k1
import web3

/// SWIP encryption-key extension: each origin's secp256k1 encryption key,
/// used only for ECDH on the origin's behalf (never to sign), derived from
/// the recovery phrase at `HDKey.Path.siteEncryptionKey(permissionKey:)` so
/// a restored phrase gives the same key in any conforming implementation.
enum SwarmEncryptionKey {
    /// `limits.maxSharedSecretKeys` (the SWIP's recommended default).
    static let maxSharedSecretKeys = 256

    /// 33-byte compressed public key, lowercase hex without `0x`.
    static func publicKeyHex(privateKey: Data) throws -> String {
        let key = try secp256k1.KeyAgreement.PrivateKey(dataRepresentation: privateKey, format: .compressed)
        return key.publicKey.dataRepresentation.web3.hexString.web3.noHexPrefix
    }

    /// A page-supplied public key: compressed (`02`/`03` + 64 hex) or
    /// uncompressed (`04` + 128 hex), case-insensitive, `0x` optional, and
    /// a point on secp256k1 (libsecp256k1's parse rejects any other, and
    /// the point at infinity has no encoding here). Nil otherwise.
    static func parsePublicKey(_ raw: Any?) -> secp256k1.KeyAgreement.PublicKey? {
        guard var hex = (raw as? String)?.lowercased() else { return nil }
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        let format: secp256k1.Format
        switch (hex.count, hex.prefix(2)) {
        case (66, "02"), (66, "03"): format = .compressed
        case (130, "04"): format = .uncompressed
        default: return nil
        }
        guard let bytes = Data(hex: hex) else { return nil }
        return try? secp256k1.KeyAgreement.PublicKey(dataRepresentation: bytes, format: format)
    }

    /// ECDH: the 32-byte big-endian x coordinate of `d · P` for each key,
    /// lowercase hex — what the other party computes from its private key
    /// and this origin's public key. Leading zero bytes are kept (the page
    /// strips them where a protocol such as ACT wants `big.Int.Bytes()`).
    static func sharedSecrets(
        privateKey: Data, publicKeys: [secp256k1.KeyAgreement.PublicKey]
    ) throws -> [String] {
        let key = try secp256k1.KeyAgreement.PrivateKey(dataRepresentation: privateKey)
        return try publicKeys.map { publicKey in
            let shared = try key.sharedSecretFromKeyAgreement(with: publicKey, format: .compressed)
            // Compressed point: a parity byte, then x.
            let point = shared.withUnsafeBytes { Data($0) }
            return point.dropFirst().web3.hexString.web3.noHexPrefix
        }
    }
}
