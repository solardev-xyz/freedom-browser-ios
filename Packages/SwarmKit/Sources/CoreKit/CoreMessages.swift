import Foundation

/// Who asks (freedom-core design 0001, Caller context). The app says it, a
/// page never does.
public enum CoreCaller: Encodable, Sendable, Equatable {
    /// The app's own screens.
    case chrome
    /// The app's own work, with no tap behind it.
    case shell
    /// A web page, as the app knows it.
    case page(CorePage)

    private enum Keys: CodingKey { case caller, page }

    public func encode(to encoder: Encoder) throws {
        var members = encoder.container(keyedBy: Keys.self)
        switch self {
        case .chrome: try members.encode("chrome", forKey: .caller)
        case .shell: try members.encode("shell", forKey: .caller)
        case .page(let page):
            try members.encode("page", forKey: .caller)
            try members.encode(page, forKey: .page)
        }
    }
}

/// The document a page's request came from (freedom-core design 0012,
/// PageContext).
public struct CorePage: Codable, Sendable, Hashable {
    /// The key its permissions are under, or nothing for a document without
    /// one. What is read from outside is asked for it all the same.
    public var origin: String
    /// The same of the page at the top of its tab.
    public var top_origin: String
    public var frame: Int
    /// The document's own number. No two in one run have the same.
    public var navigation: Int
    /// Whether an agent holds the tab. A request that doesn't say so gets no
    /// "Always allow". What the engine sends about a page has it never.
    public var agent: Bool?
    /// The `ipns://` key a page with a DNS name was loaded from. The engine
    /// checks before each use of a permission that the name still leads there.
    public var transport_key: String?

    public init(
        origin: String, top_origin: String, frame: Int, navigation: Int, agent: Bool?, transport_key: String? = nil
    ) {
        self.origin = origin
        self.top_origin = top_origin
        self.frame = frame
        self.navigation = navigation
        self.agent = agent
        self.transport_key = transport_key
    }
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
    /// Its number, for what the app asks the engine about it.
    public let id: UInt64
    private let json: Data

    init(id: UInt64, method: String, params: Data) {
        self.id = id
        self.method = method
        json = params
    }

    public func params<Params: Decodable>(_: Params.Type = Params.self) throws -> Params {
        try JSONDecoder().decode(Params.self, from: json)
    }

    /// The app's own request that the engine asks this for, if there is one.
    var parent: UInt64? { try? members().read("for") }

    /// The params as they arrived, for what is handed on unread.
    public func members() throws -> CoreMembers { try CoreMembers(json) }
}

/// Something the engine says by itself. It says that something has changed,
/// and never what a screen needs: that is asked for.
public struct CoreEvent: Sendable, Equatable {
    /// `vault.locked`, `approval.changed`, `send.changed`, …
    public let name: String
    private let json: Data?

    init(name: String, data: Data?) {
        self.name = name
        json = data
    }

    /// The members the event defines, or nil when they aren't of that shape.
    public func data<Content: Decodable>(_: Content.Type = Content.self) -> Content? {
        json.flatMap { try? JSONDecoder().decode(Content.self, from: $0) }
    }
}

/// A reply that is JSON already. It goes out as it is written, and only
/// whole: nothing else can hold one.
public struct CoreJSON: Encodable, Sendable, Equatable {
    public let data: Data

    public init(_ data: Data) { self.data = data }

    public func encode(to encoder: Encoder) throws {
        throw EncodingError.invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "Not a whole reply"))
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

/// Which of a method's rules the engine's request broke, where the design
/// has the app say so (0015, Requests the core makes).
public struct CoreBrokenRule: Error, Sendable, Equatable {
    public let rule: String

    public init(_ rule: String) { self.rule = rule }
}

/// A message, checked as far as the protocol goes. A value in it is still
/// JSON, for whoever it is for to read.
enum CoreMessage: Equatable {
    case request(CoreRequest)
    case response(id: UInt64, CoreOutcome)
    case cancel(id: UInt64)
    case event(CoreEvent)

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
            self = .request(CoreRequest(id: try id(), method: try members.read("method"), params: params))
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
        case "event": self = .event(CoreEvent(name: try members.read("event"), data: members["data"]))
        default: throw CoreMalformed()
        }
    }

    // MARK: - Writing them

    static func request(_ id: UInt64, _ method: String, _ params: some Encodable, _ caller: CoreCaller) throws -> Data {
        try encode(RequestEnvelope(id: id, method: method, params: params, context: caller))
    }

    static func cancel(_ id: UInt64) -> Data {
        Data(#"{"type":"cancel","id":\#(id)}"#.utf8)
    }

    static func result(_ id: UInt64, _ result: some Encodable) throws -> Data {
        if let json = result as? CoreJSON {
            return Data(#"{"type":"response","id":\#(id),"result":"#.utf8) + json.data + Data("}".utf8)
        }
        return try encode(ReplyEnvelope(id: id, result: result))
    }

    static func refusal(_ id: UInt64, _ refusal: CoreRefusal) -> Data {
        let code = refusal.rawValue
        return Data(#"{"type":"response","id":\#(id),"error":{"code":"\#(code)","message":"\#(code)"}}"#.utf8)
    }

    static func refusal(_ id: UInt64, _ broken: CoreBrokenRule) -> Data {
        let error = #"{"code":"invalid_argument","message":"\#(broken.rule)","data":{"rule":"\#(broken.rule)"}}"#
        return Data(#"{"type":"response","id":\#(id),"error":\#(error)}"#.utf8)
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
            throw Self.unsent(json)
        }
    }

    func members() throws -> CoreMembers {
        switch self {
        case .error(let error): throw error
        case .result(let json):
            let members = try CoreMembers(json)
            if members["reply_too_large"] == Data("true".utf8) { throw Self.unsent(json) }
            return members
        }
    }

    /// The engine's word that its result was too large to send.
    private static func unsent(_ json: Data) -> CoreError {
        CoreError(
            code: CoreError.stateUnknown,
            message: "Freedom couldn't confirm whether that took effect. Check, then try again if it didn't.",
            data: json
        )
    }
}

/// The members of a JSON object, each as the JSON it arrived as. What isn't
/// JSON breaks the protocol. A value Foundation can't take (more than 512
/// levels deep, say) fails whoever reads it, not the engine's run.
public struct CoreMembers: Sendable {
    public private(set) var values: [String: Data] = [:]

    public init(_ json: Data) throws {
        try json.withUnsafeBytes { bytes in
            guard String(validating: bytes, as: UTF8.self) != nil else { throw CoreMalformed() }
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

    public subscript(_ name: String) -> Data? { values[name] }

    public func read<Value: Decodable>(_ name: String, as _: Value.Type = Value.self) throws -> Value {
        guard let json = values[name] else { throw CoreMalformed() }
        return try JSONDecoder().decode(Value.self, from: json)
    }

    /// Finds where a value ends, and that it is JSON. A large result is one
    /// string, so strings are read at the speed of memory.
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
            // Where it ends, unless that quote turns out to be escaped.
            var end = at
            while true {
                if end <= at {
                    guard let quote = find(UInt8(ascii: "\""), before: bytes.count) else { throw CoreMalformed() }
                    end = quote
                }
                let quote = end
                guard let escape = find(UInt8(ascii: "\\"), before: quote) else {
                    try checkPlain(at..<quote)
                    at = quote + 1
                    return start..<at
                }
                try checkPlain(at..<escape)
                at = escape + 1
                try passEscaped()
            }
        }

        private func find(_ byte: UInt8, before end: Int) -> Int? {
            guard let first = bytes.baseAddress, at < end else { return nil }
            return memchr(first + at, Int32(byte), end - at).map { first.distance(to: UnsafeRawPointer($0)) }
        }

        /// What follows a backslash.
        private mutating func passEscaped() throws {
            guard at < bytes.count else { throw CoreMalformed() }
            let kind = bytes[at]
            at += 1
            switch kind {
            case UInt8(ascii: "u"):
                guard at + 4 <= bytes.count, bytes[at..<at + 4].allSatisfy(Self.isHexDigit) else { throw CoreMalformed() }
                at += 4
            case _ where #""\/bfnrt"#.utf8.contains(kind): break
            default: throw CoreMalformed()
            }
        }

        private static func isHexDigit(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)
        }

        /// No control character may be written as it is.
        private func checkPlain(_ range: Range<Int>) throws {
            var at = range.lowerBound
            while at + 8 <= range.upperBound {
                let word = bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self)
                // The top bit of each byte that is below 0x20.
                guard (word &- 0x2020_2020_2020_2020) & ~word & 0x8080_8080_8080_8080 == 0 else { throw CoreMalformed() }
                at += 8
            }
            guard bytes[at..<range.upperBound].allSatisfy({ $0 >= 0x20 }) else { throw CoreMalformed() }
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
    let type = "request"
    let id: UInt64
    let method: String
    let params: Params
    let context: CoreCaller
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
