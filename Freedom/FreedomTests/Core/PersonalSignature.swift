import Foundation
import web3

/// Whose a signature over a message is, worked out by other code than the
/// engine's.
enum PersonalSignature {
    static func signer(of message: String, _ signature: String) throws -> String {
        let bytes = Data(message.utf8)
        let signed = Data("\u{19}Ethereum Signed Message:\n\(bytes.count)".utf8) + bytes
        guard let signature = signature.web3.hexData else { throw CocoaError(.coderInvalidValue) }
        let address = try KeyUtil.recoverPublicKey(message: signed.web3.keccak256, signature: signature)
        return EthereumAddress(address).toChecksumAddress()
    }
}
