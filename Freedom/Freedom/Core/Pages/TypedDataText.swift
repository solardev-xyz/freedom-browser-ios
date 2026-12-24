import BigInt
import Foundation

/// Typed data in words, from the engine's view of exactly what is signed,
/// and never from the page's own (freedom-core's design 0002). All of it is
/// shown, and nothing is cut. Desktop's `typed-data-view.js` writes the same.
nonisolated struct TypedDataText {
    let view: JSONValue

    /// The domain, the type that is signed, and its message.
    var text: String {
        var lines = ["Domain:"]
        let domain = fields(of: "EIP712Domain").compactMap { field in
            view["domain"]?[field.name].map { "  \(field.name): \(field.name == "chainId" ? Self.chain($0) : Self.scalar($0))" }
        }
        lines += domain.isEmpty ? ["  (empty)"] : domain
        let type = view["primary_type"]?.string ?? ""
        lines += ["", "\(type):"]
        write(type, view["message"] ?? .null, depth: 1, to: &lines)
        return lines.joined(separator: "\n")
    }

    /// What the site sent beside it, which isn't signed.
    var ignored: String? {
        guard case .array(let names)? = view["ignored"], !names.isEmpty else { return nil }
        let list = names.compactMap(\.string).joined(separator: ", ")
        return names.count == 1
            ? "The site also sent this field, which isn't signed: \(list)"
            : "The site also sent these fields, which aren't signed: \(list)"
    }

    func warnings(_ kinds: [String], network: NetworkView, names: [String: SignView.Named]) -> [String] {
        func label(_ id: String) -> String { names[id].map { "\($0.name) (chain \(id))" } ?? "chain \(id)" }
        return kinds.map { kind in
            switch kind {
            case "chain-mismatch":
                "This data is for \(label(Self.chain(view["domain"]?["chainId"] ?? .null))), "
                    + "but the site is on \(label("\(network.id)"))."
            case "chain-absent":
                "This data names no network. The signature is valid on every network where the contract it is for exists."
            default: "The site asks for something unusual here (\(kind))."
            }
        }
    }

    // MARK: - Lines

    private struct Field { let name, type: String }

    private func fields(of type: String) -> [Field] {
        guard case .array(let fields)? = view["types"]?[type] else { return [] }
        return fields.compactMap { field in
            guard let name = field["name"]?.string, let type = field["type"]?.string else { return nil }
            return Field(name: name, type: type)
        }
    }

    private func isNested(_ type: String) -> Bool { view["types"]?[type] != nil || Self.element(of: type) != nil }

    /// `uint8[2]` for `uint8[2][]`, and nil for what is no list.
    private static func element(of type: String) -> String? {
        guard type.hasSuffix("]"), let start = type.lastIndex(of: "[") else { return nil }
        return String(type[..<start])
    }

    private func write(_ type: String, _ value: JSONValue, depth: Int, to lines: inout [String]) {
        let pad = String(repeating: "  ", count: depth)
        if let element = Self.element(of: type) {
            guard case .array(let items) = value, !items.isEmpty else {
                lines[lines.count - 1] += " (empty)"
                return
            }
            for (number, item) in items.enumerated() {
                if isNested(element) {
                    lines.append("\(pad)[\(number)]:")
                    write(element, item, depth: depth + 1, to: &lines)
                } else {
                    lines.append("\(pad)[\(number)]: \(Self.scalar(item))")
                }
            }
            return
        }
        let fields = fields(of: type)
        if fields.isEmpty { lines.append("\(pad)(no fields)") }
        for field in fields {
            let item = value[field.name] ?? .null
            if isNested(field.type) {
                lines.append("\(pad)\(field.name) (\(field.type)):")
                write(field.type, item, depth: depth + 1, to: &lines)
            } else {
                lines.append("\(pad)\(field.name): \(Self.scalar(item))")
            }
        }
    }

    private static func scalar(_ value: JSONValue) -> String {
        if let string = value.string { return string }
        return (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The engine writes a network's number in hex.
    private static func chain(_ value: JSONValue) -> String {
        guard let hex = value.string, hex.hasPrefix("0x"), let number = BigUInt(hex.dropFirst(2), radix: 16) else {
            return scalar(value)
        }
        return String(number)
    }
}
