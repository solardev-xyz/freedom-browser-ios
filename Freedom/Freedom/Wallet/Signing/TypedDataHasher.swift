import BigInt
import Foundation
import GenericJSON
import web3

/// The EIP-712 hash that `eth_signTypedData_v4` signs.
///
/// Stands in for web3.swift's `TypedData.signableHash()`, which trusts the
/// page's values to match the page's types: it traps on some that don't,
/// and hashes others into something no contract would accept. Here one walk
/// both checks and encodes, so what passes is what gets signed, and anything
/// that doesn't fit its type is an error. The rules are ethers', as on
/// desktop, and the tests hold its hashes.
struct TypedDataHasher {
    typealias Error = TypedDataCoder.Error

    static func signableHash(_ typed: TypedData) throws -> Data {
        guard typed.types.count <= maxTypes,
              typed.types.values.reduce(0, { $0 + $1.count }) <= maxFields else {
            throw Error.invalid("types has too many entries.")
        }
        // Signers disagree on whether such a payload has a message at all.
        guard typed.primaryType != "EIP712Domain" else {
            throw Error.invalid("primaryType can't be EIP712Domain.")
        }
        var hasher = TypedDataHasher(types: typed.types)
        let domain = try hasher.hashStruct(typed.domain, type: "EIP712Domain", at: "domain")
        let message = try hasher.hashStruct(typed.message, type: typed.primaryType, at: "message")
        return (Data([0x19, 0x01]) + domain + message).web3.keccak256
    }

    /// `typed` without what its types don't declare. Such values aren't in
    /// the hash, so the user must not be shown them as if they were signed.
    static func signedPart(of typed: TypedData) -> TypedData {
        var signed = typed
        signed.domain = declared(typed.domain, type: "EIP712Domain", in: typed.types)
        signed.message = declared(typed.message, type: typed.primaryType, in: typed.types)
        return signed
    }

    private static func declared(_ value: JSON, type: String, in types: [String: [TypedVariable]]) -> JSON {
        if let array = ArrayType(type), let elements = value.arrayValue {
            return .array(elements.map { declared($0, type: array.element, in: types) })
        }
        guard let fields = types[type], let object = value.objectValue else { return value }
        return .object(fields.reduce(into: [:]) { signed, field in
            signed[field.name] = object[field.name].map { declared($0, type: field.type, in: types) }
        })
    }

    /// Bounds on the type text a page can make the app hash. Real payloads
    /// have a handful of types.
    private static let maxTypes = 256
    private static let maxFields = 1024
    private static let maxNameLength = 256
    /// A 256-bit number is 78 decimal digits; the rest is room for zeros.
    private static let maxDigits = 256

    private let types: [String: [TypedVariable]]
    private var typeHashes: [String: Data] = [:]

    private init(types: [String: [TypedVariable]]) {
        self.types = types
    }

    // MARK: - Values

    private mutating func hashStruct(_ value: JSON, type: String, at path: String) throws -> Data {
        guard let fields = types[type] else { throw Error.missingType(type) }
        guard let object = value.objectValue else { throw Error.invalid("\(path) is not an object.") }
        var encoded = try typeHash(type)
        for field in fields {
            let path = "\(path).\(field.name)"
            guard let value = object[field.name] else { throw Error.invalid("\(path) is missing.") }
            encoded += try encode(value, type: field.type, at: path)
        }
        return encoded.web3.keccak256
    }

    /// 32 bytes, whatever the type.
    private mutating func encode(_ value: JSON, type: String, at path: String) throws -> Data {
        if let array = ArrayType(type) {
            guard let elements = value.arrayValue else { throw Error.invalid("\(path) is not an array.") }
            guard array.count == nil || array.count == elements.count else {
                throw Error.invalid("\(path) doesn't have the length of \(type).")
            }
            var encoded = Data()
            for (index, element) in elements.enumerated() {
                encoded += try encode(element, type: array.element, at: "\(path)[\(index)]")
            }
            return encoded.web3.keccak256
        }
        if types[type] != nil {
            return try hashStruct(value, type: type, at: path)
        }
        guard let encoded = AtomicType(type)?.encode(value) else {
            throw Error.invalid("\(path) is not a valid \(type).")
        }
        return encoded
    }

    // MARK: - Types

    /// `keccak256(encodeType)`: the type's own text, then every type it
    /// reaches, by name.
    private mutating func typeHash(_ type: String) throws -> Data {
        if let known = typeHashes[type] { return known }
        var reached: Set<String> = [type]
        var pending = [type]
        while let next = pending.popLast() {
            for base in try checkedFieldTypes(of: next) where reached.insert(base).inserted {
                pending.append(base)
            }
        }
        let text = ([type] + reached.subtracting([type]).sorted()).map { name in
            "\(name)(\(types[name, default: []].map { "\($0.type) \($0.name)" }.joined(separator: ",")))"
        }.joined()
        let hash = Data(text.utf8).web3.keccak256
        typeHashes[type] = hash
        return hash
    }

    /// The structs `type`'s fields use, once its names are known to be safe
    /// to write into the type text.
    private func checkedFieldTypes(of type: String) throws -> [String] {
        // A struct called `uint8` would be read as the number by some
        // signers and as the struct by others.
        guard Self.isName(type), AtomicType(type) == nil else {
            throw Error.invalid("types has an invalid type name.")
        }
        var names: Set<String> = []
        return try types[type, default: []].compactMap { field in
            guard Self.isFieldName(field.name), names.insert(field.name).inserted else {
                throw Error.invalid("\(type) has an invalid field name.")
            }
            guard field.type.utf8.count <= Self.maxNameLength else {
                throw Error.invalid("\(type) has an invalid field type.")
            }
            var base = field.type
            while let array = ArrayType(base) { base = array.element }
            if types[base] != nil { return base }
            guard AtomicType(base) != nil else { throw Error.missingType(base) }
            return nil
        }
    }

    /// Any visible ASCII but the characters that give the type text its
    /// structure, which could make two sets of types read the same. Wider
    /// than an identifier on purpose: Hyperliquid signs
    /// `HyperliquidTransaction:Withdraw`.
    private static func isName(_ name: some StringProtocol) -> Bool {
        (1...maxNameLength).contains(name.utf8.count)
            && name.utf8.allSatisfy { (0x21...0x7e).contains($0) && !"()[],".utf8.contains($0) }
    }

    /// A field may be called `Token name`: no type has a space in it, so the
    /// first one still ends the type.
    private static func isFieldName(_ name: String) -> Bool {
        name.utf8.count <= maxNameLength && name.split(separator: " ", omittingEmptySubsequences: false).allSatisfy(isName)
    }

    /// `Order[]` or `Order[2]`, one dimension at a time from the outside.
    private struct ArrayType {
        let element: String
        /// `nil` for `[]`.
        let count: Int?

        init?(_ type: String) {
            guard type.hasSuffix("]"), let open = type.lastIndex(of: "[") else { return nil }
            let digits = type[type.index(after: open)...].dropLast()
            if digits.isEmpty {
                count = nil
            } else {
                guard digits.utf8.allSatisfy(isDigit), let count = Int(digits) else { return nil }
                self.count = count
            }
            element = String(type[..<open])
        }
    }

    private enum AtomicType {
        case string, bytes, bool, address
        case fixedBytes(Int)
        case integer(bits: Int, signed: Bool)

        init?(_ type: String) {
            switch type {
            case "string": self = .string
            case "bytes": self = .bytes
            case "bool": self = .bool
            case "address": self = .address
            // The type text keeps the short form, as written.
            case "uint": self = .integer(bits: 256, signed: false)
            case "int": self = .integer(bits: 256, signed: true)
            default:
                if let size = Self.size(type, after: "bytes"), (1...32).contains(size) {
                    self = .fixedBytes(size)
                } else if let bits = Self.size(type, after: "uint"), Self.isWidth(bits) {
                    self = .integer(bits: bits, signed: false)
                } else if let bits = Self.size(type, after: "int"), Self.isWidth(bits) {
                    self = .integer(bits: bits, signed: true)
                } else {
                    return nil
                }
            }
        }

        private static func size(_ type: String, after prefix: String) -> Int? {
            guard type.hasPrefix(prefix) else { return nil }
            let digits = type.dropFirst(prefix.count)
            guard digits.first != "0", digits.utf8.allSatisfy(isDigit) else { return nil }
            return Int(digits)
        }

        private static func isWidth(_ bits: Int) -> Bool {
            (8...256).contains(bits) && bits.isMultiple(of: 8)
        }

        /// `nil` when the value doesn't fit the type.
        func encode(_ value: JSON) -> Data? {
            switch self {
            case .string:
                return value.stringValue.map { Data($0.utf8).web3.keccak256 }
            case .bytes:
                return value.stringValue.flatMap(hexBytes)?.web3.keccak256
            case .fixedBytes(let size):
                guard let bytes = value.stringValue.flatMap(hexBytes), bytes.count == size else { return nil }
                return bytes + Data(count: 32 - size)
            case .bool:
                return value.boolValue.map { Data(count: 31) + [$0 ? 1 : 0] }
            case .address:
                guard let text = value.stringValue, let bytes = hexBytes(text), bytes.count == 20 else { return nil }
                // Mixed case is a checksum, and a wrong one is a typo.
                let digits = text.dropFirst(2)
                guard digits == digits.lowercased() || digits == digits.uppercased()
                        || text == Hex.checksummed(text) else { return nil }
                return Data(count: 12) + bytes
            case .integer(let bits, let signed):
                guard let number = quantity(value) else { return nil }
                let limit = BigInt(1) << (signed ? bits - 1 : bits)
                guard number < limit, number >= (signed ? -limit : 0) else { return nil }
                let word = (number < 0 ? number + (BigInt(1) << 256) : number).magnitude.serialize()
                return Data(count: 32 - word.count) + word
            }
        }
    }

    // MARK: - Text

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)
    }

    private static func hexBytes(_ text: String) -> Data? {
        let digits = text.dropFirst(2)
        guard text.hasPrefix("0x"), digits.utf8.count.isMultiple(of: 2),
              digits.utf8.allSatisfy(isHexDigit) else { return nil }
        return digits.isEmpty ? Data() : Data(hex: text)
    }

    /// A whole JSON number JavaScript can hold exactly, or a decimal or
    /// `0x` string, either with a leading minus.
    private static func quantity(_ value: JSON) -> BigInt? {
        if let number = value.doubleValue {
            guard let whole = Int64(exactly: number), whole.magnitude < 1 << 53 else { return nil }
            return BigInt(whole)
        }
        guard let text = value.stringValue else { return nil }
        let isNegative = text.hasPrefix("-")
        let unsigned = isNegative ? text.dropFirst() : text[...]
        let isHex = unsigned.hasPrefix("0x") || unsigned.hasPrefix("0X")
        let digits = isHex ? unsigned.dropFirst(2) : unsigned
        guard (1...maxDigits).contains(digits.utf8.count),
              digits.utf8.allSatisfy(isHex ? isHexDigit : isDigit),
              let magnitude = BigInt(digits, radix: isHex ? 16 : 10) else { return nil }
        return isNegative ? -magnitude : magnitude
    }
}
