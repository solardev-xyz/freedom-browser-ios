import Foundation

/// The frame kinds of freedom-core's protocol that carry messages (its
/// `fc-protocol/src/frame.rs`). `CoreStreams` has the others.
struct CoreFrame: Sendable, Equatable {
    static let message: UInt8 = 0x01
    static let fragment: UInt8 = 0x10
    static let last: UInt8 = 0x11
    static let begin: UInt8 = 0x12
    static let credit: UInt8 = 0x13

    /// The largest payload of one frame. Only a response may be larger, in
    /// fragments.
    static let maxPayload = 1 << 20
    static let maxMessage = 32 << 20

    let kind: UInt8
    let payload: Data

    struct Begin: Equatable {
        let id: UInt64
        let bytes: Int

        init(_ json: Data) throws {
            let members = try CoreMembers(json)
            guard members.values.count == 2 else { throw CoreMalformed() }
            (id, bytes) = (try members.read("id"), try members.read("bytes"))
        }
    }
}

/// A frame or message that breaks the protocol.
struct CoreMalformed: Error {}

/// A response arriving in fragments.
struct CoreReassembly {
    let id: UInt64
    private let bytes: Int
    private var received = Data()

    /// Only for a begin that names a request still waiting: it reserves the
    /// whole response.
    init(_ begin: CoreFrame.Begin) throws {
        guard begin.bytes > 0, begin.bytes <= CoreFrame.maxMessage else { throw CoreMalformed() }
        id = begin.id
        bytes = begin.bytes
        received.reserveCapacity(bytes)
    }

    /// Takes a fragment; the whole response with the last one.
    mutating func take(_ payload: Data, isLast: Bool) throws -> Data? {
        guard !payload.isEmpty, received.count + payload.count <= bytes else { throw CoreMalformed() }
        received.append(payload)
        guard isLast else { return nil }
        guard received.count == bytes else { throw CoreMalformed() }
        return received
    }
}

/// What the app has yet to send. Whole messages go out in their order, and
/// before the next fragment of a large reply: a cancel or a credit never
/// waits for 32 MiB. After many of them the fragment has its turn.
struct CoreOutbox {
    private struct Message {
        let frame: CoreFrame
        /// The request it is, if it is one.
        var request: UInt64?
        /// Whose answer it is a piece of, if it is one.
        var stream: UInt64?
    }

    private struct LargeReply {
        let id: UInt64
        let reply: Data
        /// Nil before its begin.
        var sent: Int?
    }

    private var messages: [Message] = []
    /// Whole messages sent since the last frame of a large reply.
    private var burst = 0
    static let maxBurst = 64
    /// One is on its way at a time: the engine returns the credit when it
    /// has read it.
    private var large: [LargeReply] = []
    private var holdsCredit = true
    /// Bytes held: until they are sent, not only handed out.
    private(set) var bytes = 0
    /// Of those, what `sent` frees.
    private var leaving = 0
    /// Whole messages waiting.
    var waiting: Int { messages.count }

    mutating func append(_ kind: UInt8, _ payload: Data, request: UInt64? = nil) {
        messages.append(Message(frame: CoreFrame(kind: kind, payload: payload), request: request))
        bytes += payload.count
    }

    /// A piece of a body, or its end. It stays behind the answer it belongs
    /// to.
    mutating func append(_ kind: UInt8 = CoreFrame.data, piece: Data, of id: UInt64) {
        messages.append(Message(frame: CoreFrame(kind: kind, payload: piece), stream: id))
        bytes += piece.count
    }

    /// Drops what hasn't left of a body. False if there is nothing.
    @discardableResult
    mutating func withdraw(piecesOf id: UInt64) -> Bool {
        let before = messages.count
        messages.removeAll {
            guard $0.stream == id else { return false }
            bytes -= $0.frame.payload.count
            return true
        }
        return messages.count < before
    }

    mutating func append(reply: Data, to id: UInt64) {
        guard reply.count > CoreFrame.maxPayload else { return append(CoreFrame.message, reply) }
        large.append(LargeReply(id: id, reply: reply))
        bytes += reply.count
    }

    /// Takes back a request that hasn't left. False if there is none.
    mutating func withdraw(request id: UInt64) -> Bool {
        guard let index = messages.firstIndex(where: { $0.request == id }) else { return false }
        bytes -= messages.remove(at: index).frame.payload.count
        return true
    }

    /// Takes back a large reply that hasn't begun. False if there is none.
    mutating func withdraw(reply id: UInt64) -> Bool {
        guard let index = large.firstIndex(where: { $0.id == id && $0.sent == nil }) else { return false }
        bytes -= large.remove(at: index).reply.count
        return true
    }

    mutating func returnCredit() throws {
        guard !holdsCredit, large.first?.sent == nil else { throw CoreMalformed() }
        holdsCredit = true
    }

    /// The next frame to send, taken out. `sent` says when it has gone.
    mutating func next() -> CoreFrame? {
        let largeIsDue = large.first.map { $0.sent != nil || holdsCredit } ?? false
        if !messages.isEmpty, burst < Self.maxBurst || !largeIsDue {
            burst += 1
            let frame = messages.removeFirst().frame
            leaving = frame.payload.count
            return frame
        }
        guard largeIsDue else { return nil }
        burst = 0
        let (id, reply, sent) = (large[0].id, large[0].reply, large[0].sent)
        guard let sent else {
            holdsCredit = false
            large[0].sent = 0
            return CoreFrame(kind: CoreFrame.begin, payload: Data(#"{"id":\#(id),"bytes":\#(reply.count)}"#.utf8))
        }
        let end = min(sent + CoreFrame.maxPayload, reply.count)
        let isLast = end == reply.count
        if isLast {
            large.removeFirst()
            leaving = reply.count
        } else {
            large[0].sent = end
        }
        let start = reply.startIndex
        return CoreFrame(
            kind: isLast ? CoreFrame.last : CoreFrame.fragment, payload: reply[(start + sent)..<(start + end)]
        )
    }

    mutating func sent() {
        bytes -= leaving
        leaving = 0
    }
}
