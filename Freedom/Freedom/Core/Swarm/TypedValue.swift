import Foundation

/// A value as JavaScript holds it, which JSON would lose (freedom-core's
/// design 0015, "Main's encoding of a request"): what a page sent, and what
/// the engine's Swarm stores take and answer.
nonisolated struct TypedValue: Codable, Equatable, Sendable {
    let json: JSONValue

    init(json: JSONValue) { self.json = json }
    init(from decoder: Decoder) throws { json = try JSONValue(from: decoder) }
    func encode(to encoder: Encoder) throws { try json.encode(to: encoder) }

    init(_ string: String) { json = ["string": .string(string)] }
    init(_ number: Int) { json = ["number": .string("\(number)")] }
    init(_ bool: Bool) { json = ["boolean": .bool(bool)] }

    init(_ members: KeyValuePairs<String, TypedValue>) {
        json = ["object": .array(members.map { .array([.string($0.key), $0.value.json]) })]
    }

    static let undefined = TypedValue(json: ["undefined": true])

    // MARK: - Reading a page's

    var string: String? { json["string"]?.string }
    var bool: Bool? { if case .bool(let bool)? = json["boolean"] { bool } else { nil } }
    var isUndefined: Bool { json["undefined"] != nil }

    /// How many bytes it is to a method that reads bytes there.
    var byteCount: Int? {
        guard case .number(let count)? = json["bytes"] ?? json["string_bytes"] else { return nil }
        return Int(exactly: count)
    }

    var items: [TypedValue]? {
        guard case .array(let items)? = json["array"] else { return nil }
        return items.map(TypedValue.init(json:))
    }

    subscript(name: String) -> TypedValue? {
        guard case .array(let pairs)? = json["object"] else { return nil }
        for case .array(let pair) in pairs where pair.count == 2 && pair[0] == .string(name) {
            return TypedValue(json: pair[1])
        }
        return nil
    }

    /// How long the bytes are that it has beside it, by their numbers. Nil
    /// if two have the same.
    var parts: [Int: Int]? {
        var found: [Int: Int] = [:]
        var isValid = true
        func look(_ value: JSONValue) {
            switch value {
            case .array(let items): items.forEach(look)
            case .object(let members):
                if case .number(let part)? = members["part"] {
                    guard let number = Int(exactly: part), let length = TypedValue(json: value).byteCount,
                          found.updateValue(length, forKey: number) == nil else { return isValid = false }
                }
                members.values.forEach(look)
            default: break
            }
        }
        look(json)
        return isValid ? found : nil
    }

    // MARK: - Reading the engine's

    /// The same as JSON, as `JSON.stringify` would write it.
    var plain: JSONValue? {
        guard case .object(let tagged) = json, tagged.count == 1, let (tag, content) = tagged.first else { return nil }
        switch (tag, content) {
        case ("string", .string), ("boolean", .bool): return content
        case ("bigint", .string): return content
        case ("number", .string(let text)): return Double(text).map { $0.isFinite ? .number($0) : .null }
        case ("null", _): return .null
        case ("array", .array(let items)):
            return .array(items.map { TypedValue(json: $0).plain ?? .null })
        case ("object", .array(let pairs)):
            var members: [String: JSONValue] = [:]
            for case .array(let pair) in pairs where pair.count == 2 {
                if let name = pair[0].string { members[name] = TypedValue(json: pair[1]).plain }
            }
            return .object(members)
        default: return nil
        }
    }

    func decoded<Value: Decodable>(as _: Value.Type = Value.self) throws -> Value {
        try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(plain ?? .null))
    }
}
