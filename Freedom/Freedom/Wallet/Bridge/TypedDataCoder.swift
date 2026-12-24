import Foundation
import web3

/// Dapps pass `typedData` either as a JSON string or as a JSON object —
/// decode both via JSONSerialization, then through the typed decoder.
/// Shared by the dapp bridge and the openlv wallet endpoint.
enum TypedDataCoder {
    enum Error: Swift.Error, LocalizedError, Equatable {
        /// `types` lacks a type the payload names.
        case missingType(String)
        /// The payload breaks its own types, or uses a type we can't hash.
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .missingType(let name):
                return "types is missing an entry for \"\(name)\"."
            case .invalid(let reason):
                return reason
            }
        }
    }

    /// Throws for a payload that can't be signed, so the page gets its
    /// error before the user is asked anything. What it returns holds only
    /// what gets signed.
    static func decode(_ param: Any) throws -> TypedData {
        let data: Data
        if let string = param as? String {
            data = Data(string.utf8)
        } else if let object = param as? [String: Any], JSONSerialization.isValidJSONObject(object) {
            // Checked first: a page's `NaN` or `Date` arrives here too, and
            // JSONSerialization raises on those instead of throwing.
            data = try JSONSerialization.data(withJSONObject: object)
        } else {
            throw PersonalSignCoder.Error.badParams
        }
        let typed = try JSONDecoder().decode(TypedData.self, from: data)
        _ = try TypedDataHasher.signableHash(typed)
        return TypedDataHasher.signedPart(of: typed)
    }
}
