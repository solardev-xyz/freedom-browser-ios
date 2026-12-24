import Foundation

/// Bodies of any length, in both directions (freedom-core's designs 0007 and
/// 0015, Streams). A body follows the answer to a request, whoever asked:
/// data, then one end or one abort. Whoever reads returns credit for what it
/// has read, so neither side holds more than a window of it.
extension CoreFrame {
    static let data: UInt8 = 0x02
    static let end: UInt8 = 0x03
    static let abort: UInt8 = 0x04
    static let streamCredit: UInt8 = 0x05

    static let window = 128 << 10
    static let maxData = 64 << 10

    /// Each starts with the number of the request it answers.
    static func stream(_ id: UInt64, _ rest: Data = Data()) -> Data {
        withUnsafeBytes(of: id.bigEndian) { Data($0) } + rest
    }

    /// The number, and what follows it.
    static func read(stream payload: Data) throws -> (id: UInt64, rest: Data) {
        guard payload.count >= 8 else { throw CoreMalformed() }
        let id = payload.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard id > 0, id < 1 << 53 else { throw CoreMalformed() }
        return (id, payload.dropFirst(8))
    }
}

/// Why a body stopped before its end.
public struct CoreStreamError: Error, Codable, Sendable, Equatable {
    public let code: String
    public let message: String
    /// What the system says of the file it was read from.
    let error_code: String?

    public static let cancelled = CoreStreamError("cancelled")
    /// Whoever it came from had nothing more to say for a minute.
    public static let stalled = CoreStreamError("stalled")
    public static let failed = CoreStreamError("body_stream_error")
    /// The file it is read from can't be.
    public static let unreadable = CoreStreamError("body_stream_error", "EIO")
    /// More than was asked for.
    public static let tooLarge = CoreStreamError("too_large")

    private init(_ code: String, _ file: String? = nil) { (self.code, message, error_code) = (code, code, file) }

    init(json: Data) throws {
        guard (1...1024).contains(json.count) else { throw CoreMalformed() }
        self = try JSONDecoder().decode(Self.self, from: json)
    }
}

/// An answer of the app's with a body behind it.
public struct CoreStreamedReply: Encodable, Sendable {
    let head: any Encodable & Sendable
    let next: @Sendable () async throws -> Data?

    /// `next` gives one piece after the other, and nil at the end. It is
    /// asked for the next as the engine takes the last. A `CoreStreamError`
    /// it throws is what the engine hears; any other is `failed`.
    public init(_ head: some Encodable & Sendable, next: @escaping @Sendable () async throws -> Data?) {
        (self.head, self.next) = (head, next)
    }

    public func encode(to encoder: Encoder) throws { try head.encode(to: encoder) }
}

/// The body behind an answer of the engine's. Letting go of it before its
/// end tells the engine to stop.
public final class CoreBody: Sendable {
    private let session: CoreSession
    private let id: UInt64

    init(_ session: CoreSession, _ id: UInt64) { (self.session, self.id) = (session, id) }

    deinit { Task { [session, id] in await session.retire(body: id) } }

    /// The next piece, or nil at the end. Throws a `CoreStreamError` for a
    /// body that broke off, or the run's `CoreEnd`.
    public func next() async throws -> Data? { try await session.next(ofBody: id) }

    /// Tells the engine to stop, now: it hears nothing about the body after
    /// this has returned.
    public func stop() async { await session.retire(body: id) }
}
