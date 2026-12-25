import Foundation

/// Who asks (freedom-core design 0001, Caller context). The app says it, a
/// page never does.
public enum CoreCaller: String, Codable, Sendable {
    /// The app's own screens.
    case chrome
    /// The app's own work, with no tap behind it.
    case shell
}

/// The engine's answer to a request it didn't fulfil.
public struct CoreError: Error, Sendable, Equatable {
    /// A change was made or not, and the engine's answer didn't fit: read
    /// the state again (`details`' `reread` says where), never ask again
    /// blindly.
    public static let stateUnknown = "state_unknown"

    /// `busy`, `deadline`, `resolution_failed`, … (`fc-protocol/src/error.rs`).
    public let code: String
    public let message: String
    private let data: Data?

    public init(code: String, message: String) {
        self.init(code: code, message: message, data: nil)
    }

    fileprivate init(code: String, message: String, data: Data?) {
        self.code = code
        self.message = message
        self.data = data
    }

    /// What the error says beside its code: the members a method defines for
    /// it. Nil when it has none of that shape.
    public func details<Details: Decodable>(_: Details.Type = Details.self) -> Details? {
        data.flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
    }

    public static func == (one: Self, other: Self) -> Bool {
        (one.code, one.message) == (other.code, other.message)
    }
}

/// One of the engine's own requests: something only the app can do.
public struct CoreRequest: Sendable, Equatable {
    public let method: String
    private let json: Data

    init(method: String, params: Data) {
        self.method = method
        json = params
    }

    public func params<Params: Decodable>(_: Params.Type = Params.self) throws -> Params {
        try JSONDecoder().decode(Params.self, from: json)
    }
}

/// Why the app didn't do what the engine asked. Names and chain data take
/// each of these; for the chain's, any other code is a broken protocol. No
/// text goes with them: an address or a server's words could tell on the
/// user.
public enum CoreRefusal: String, Error, Sendable {
    case timeout
    case network
    case refused
    case tooLarge = "too_large"
    case cancelled
    case staleGeneration = "stale_generation"
    case busy
}

/// A message, checked as far as the protocol goes. A value in it is still
/// JSON, for whoever it is for to read.
enum CoreMessage: Equatable {
    case request(id: UInt64, CoreRequest)
    case response(id: UInt64, CoreOutcome)
    case cancel(id: UInt64)
    case event(String)

    init(_ json: Data) throws {
        let members = try CoreMembers(json)
        func id() throws -> UInt64 {
            let id: UInt64 = try members.read("id")
            guard id > 0, id < 1 << 53 else { throw CoreMalformed() }
            return id
        }
        switch try members.read("type") as String {
        case "request":
            guard let params = members["params"] else { throw CoreMalformed() }
            self = .request(id: try id(), CoreRequest(method: try members.read("method"), params: params))
        case "response":
            switch (members["result"], members["error"]) {
            case (let result?, nil): self = .response(id: try id(), .result(result))
            case (nil, let error?):
                let error = try CoreMembers(error)
                self = .response(id: try id(), .error(CoreError(
                    code: try error.read("code"), message: try error.read("message"), data: error["data"]
                )))
            default: throw CoreMalformed()
            }
        case "cancel": self = .cancel(id: try id())
        case "event": self = .event(try members.read("event"))
        default: throw CoreMalformed()
        }
    }

    // MARK: - Writing them

    static func request(_ id: UInt64, _ method: String, _ params: some Encodable, _ caller: CoreCaller) throws -> Data {
        try encode(RequestEnvelope(id: id, method: method, params: params, context: .init(caller: caller)))
    }

    static func cancel(_ id: UInt64) -> Data {
        Data(#"{"type":"cancel","id":\#(id)}"#.utf8)
    }

    static func result(_ id: UInt64, _ result: some Encodable) throws -> Data {
        try encode(ReplyEnvelope(id: id, result: result))
    }

    static func refusal(_ id: UInt64, _ refusal: CoreRefusal) -> Data {
        let code = refusal.rawValue
        return Data(#"{"type":"response","id":\#(id),"error":{"code":"\#(code)","message":"\#(code)"}}"#.utf8)
    }

    /// The engine reads a body in base64 as it is written, so no slash may
    /// be written `\/`.
    private static func encode(_ message: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(message)
    }
}

/// What the engine answered.
enum CoreOutcome: Sendable, Equatable {
    case result(Data)
    case error(CoreError)

    func value<Value: Decodable>() throws -> Value {
        switch self {
        case .error(let error): throw error
        case .result(let json):
            if let value = try JSONDecoder().decode(ResultShape<Value>.self, from: json).value { return value }
            throw CoreError(
                code: CoreError.stateUnknown,
                message: "Freedom couldn't confirm whether that took effect. Check, then try again if it didn't.",
                data: json
            )
        }
    }
}

/// The members of a JSON object, each as the JSON it arrived as. What isn't
/// JSON breaks the protocol. A value Foundation can't take (more than 512
/// levels deep, say) fails whoever reads it, not the engine's run.
struct CoreMembers {
    private(set) var values: [String: Data] = [:]

    init(_ json: Data) throws {
        try json.withUnsafeBytes { bytes in
            var scanner = Scanner(bytes: bytes)
            try scanner.pass("{")
            if scanner.peek() == UInt8(ascii: "}") {
                try scanner.pass("}")
            } else {
                var next = UInt8(ascii: ",")
                while next == UInt8(ascii: ",") {
                    let key = try JSONDecoder().decode(String.self, from: json.slice(try scanner.string()))
                    try scanner.pass(":")
                    let value = json.slice(try scanner.value())
                    guard values.updateValue(value, forKey: key) == nil else { throw CoreMalformed() }
                    next = scanner.peek() ?? 0
                    try scanner.pass(next == UInt8(ascii: ",") ? "," : "}")
                }
            }
            guard scanner.peek() == nil else { throw CoreMalformed() }
        }
    }

    subscript(_ name: String) -> Data? { values[name] }

    func read<Value: Decodable>(_ name: String) throws -> Value {
        guard let json = values[name] else { throw CoreMalformed() }
        return try JSONDecoder().decode(Value.self, from: json)
    }

    /// Finds where a value ends, and that it is JSON. Only what is inside a
    /// string is left to whoever reads it: a large result is one string,
    /// and its quotes are found at the speed of memory.
    private struct Scanner {
        let bytes: UnsafeRawBufferPointer
        private var at = 0

        init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

        /// The next byte that isn't space, or nil at the end.
        mutating func peek() -> UInt8? {
            while at < bytes.count {
                switch bytes[at] {
                case 0x20, 0x09, 0x0a, 0x0d: at += 1
                default: return bytes[at]
                }
            }
            return nil
        }

        mutating func pass(_ expected: Unicode.Scalar) throws {
            guard take(expected) else { throw CoreMalformed() }
        }

        private mutating func take(_ expected: Unicode.Scalar) -> Bool {
            guard peek() == UInt8(ascii: expected) else { return false }
            at += 1
            return true
        }

        mutating func string() throws -> Range<Int> {
            try pass("\"")
            let start = at - 1
            while let first = bytes.baseAddress, let quote = memchr(first + at, 0x22, bytes.count - at) {
                let end = first.distance(to: UnsafeRawPointer(quote))
                // An odd number of backslashes before it escapes it.
                var escapes = 0
                while bytes[end - 1 - escapes] == UInt8(ascii: "\\") { escapes += 1 }
                at = end + 1
                if escapes % 2 == 0 { return start..<at }
            }
            throw CoreMalformed()
        }

        mutating func value() throws -> Range<Int> {
            guard peek() != nil else { throw CoreMalformed() }
            let start = at
            // The objects (true) and arrays it is in, however many.
            var open: [Bool] = []
            repeat {
                if take("{") {
                    if !take("}") {
                        open.append(true)
                        try key()
                        continue
                    }
                } else if take("[") {
                    if !take("]") {
                        open.append(false)
                        continue
                    }
                } else if peek() == UInt8(ascii: "\"") {
                    _ = try string()
                } else {
                    try word()
                }
                while let isObject = open.last {
                    if take(",") {
                        if isObject { try key() }
                        break
                    }
                    try pass(isObject ? "}" : "]")
                    open.removeLast()
                }
            } while !open.isEmpty
            return start..<at
        }

        private mutating func key() throws {
            _ = try string()
            try pass(":")
        }

        /// A number, `true`, `false` or `null`.
        private mutating func word() throws {
            for word in ["true", "false", "null"] where bytes[at...].starts(with: word.utf8) {
                at += word.utf8.count
                return
            }
            next("-")
            if !next("0") { try digits() }
            if next(".") { try digits() }
            if next("e") || next("E") {
                if !next("+") { next("-") }
                try digits()
            }
        }

        private mutating func digits() throws {
            let start = at
            while at < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[at]) { at += 1 }
            guard at > start else { throw CoreMalformed() }
        }

        /// Passes `expected` if it is right here.
        @discardableResult
        private mutating func next(_ expected: Unicode.Scalar) -> Bool {
            guard at < bytes.count, bytes[at] == UInt8(ascii: expected) else { return false }
            at += 1
            return true
        }
    }
}

private extension Data {
    func slice(_ range: Range<Int>) -> Data { self[(startIndex + range.lowerBound)..<(startIndex + range.upperBound)] }
}

// Outside the functions that use them: Swift nests no type in a generic one.

private struct RequestEnvelope<Params: Encodable>: Encodable {
    struct Context: Encodable { let caller: CoreCaller }

    let type = "request"
    let id: UInt64
    let method: String
    let params: Params
    let context: Context
}

private struct ReplyEnvelope<Value: Encodable>: Encodable {
    let type = "response"
    let id: UInt64
    let result: Value
}

/// A result, or the engine's word that it was too large to send. No success
/// has this member, whatever else a method answers.
private struct ResultShape<Value: Decodable>: Decodable {
    private enum Keys: String, CodingKey { case replyTooLarge = "reply_too_large" }

    let value: Value?

    init(from decoder: Decoder) throws {
        if let members = try? decoder.container(keyedBy: Keys.self),
           (try? members.decode(Bool.self, forKey: .replyTooLarge)) == true {
            value = nil
        } else {
            value = try decoder.singleValueContainer().decode(Value.self)
        }
    }
}
