import Foundation

/// freedom-core's replay vectors (`vectors/*-replay.json` there, copied as
/// they are): lookups with every exchange they made and what came of them.
nonisolated struct Recording: Decodable, Sendable {
    let scenarios: [Scenario]

    struct Scenario: Decodable, Sendable {
        let id, system: String
        let world: JSONValue
        let steps: [Step]
        let io: [Exchange]
    }

    struct Step: Decodable, Sendable {
        /// Time since the step before it, in ms.
        let after: Double?
        /// What changes in the world first.
        let world: JSONValue?
        let call: Call?
        let calls: [Call]?
        let events: [JSONValue]?
        let results: [JSONValue]
    }

    struct Call: Decodable, Sendable {
        let fn: String
        let args: [JSONValue]?
        let at: Double?
    }

    struct Exchange: Decodable, Sendable {
        let id, step: Int
        let t: Double
        let end: Double?
        let kind: String
        let host, method, op, url, path, body: String?
        let params: JSONValue?
        let answer: JSONValue?
        /// The redirects and repeats of one request have the same number.
        let chain: Int?
        /// The operation this was a part of.
        let within: Int?
    }

    static func named(_ name: String) throws -> Recording {
        final class Here {}
        let url = Bundle(for: Here.self).url(forResource: name, withExtension: "json")
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        return try JSONDecoder().decode(Recording.self, from: Data(contentsOf: url))
    }
}

nonisolated enum JSONValue: Decodable, Equatable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let string = try? value.decode(String.self) {
            self = .string(string)
        } else if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let array = try? value.decode([JSONValue].self) {
            self = .array(array)
        } else {
            self = .object(try value.decode([String: JSONValue].self))
        }
    }

    init?(text: String) {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return nil }
        self = value
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let members) = self { members[key] } else { nil }
    }

    var string: String? { if case .string(let string) = self { string } else { nil } }
    var number: Double? { if case .number(let number) = self { number } else { nil } }
    var array: [JSONValue]? { if case .array(let array) = self { array } else { nil } }
    var isTrue: Bool { self == .bool(true) }

    /// `Object.assign`.
    mutating func assign(_ changes: JSONValue) {
        guard case .object(let mine) = self, case .object(let new) = changes else { return }
        self = .object(mine.merging(new) { $1 })
    }
}
