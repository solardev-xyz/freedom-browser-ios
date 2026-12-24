@testable import CoreKit
@testable import Freedom
import XCTest

/// `CoreSession` against a scripted engine: what the protocol asks of the
/// app (freedom-core's designs 0001, 0005 and 0018).
final class CoreSessionTests: XCTestCase {
    private typealias Nothing = CoreSession.Nothing
    private nonisolated struct Name: Codable, Equatable { let name: String }

    // MARK: - Asking

    func testAnswersReachWhoeverAsked() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        async let first: Name = session.request("a", Name(name: "a/1"), deadline: .vault)
        let one = try await engine.next()
        XCTAssertTrue(one.contains(#""params":{"name":"a/1"}"#), one)
        XCTAssertTrue(one.contains(#""context":{"caller":"chrome"}"#), one)
        async let second: Name = session.request("b", Name(name: "2"), as: .shell, deadline: .vault)
        let two = try await engine.next()
        XCTAssertTrue(two.contains(#""context":{"caller":"shell"}"#), two)
        engine.answer(3, #""result":{"name":"two"}"#)
        engine.answer(2, #""result":{"name":"one"}"#)
        let names = try await [first, second]
        XCTAssertEqual(names, [Name(name: "one"), Name(name: "two")])
    }

    func testAPagesRequestSaysWhichPageItIs() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let page = CorePage(origin: "ens://a.eth", top_origin: "", frame: 0, navigation: 7, agent: false)
        async let answer: Nothing = session.request("a", as: .page(page), deadline: .steps)
        let asked = try await engine.next()
        nonisolated struct Asked: Decodable {
            struct Context: Decodable { let caller: String; let page: CorePage }
            let context: Context
        }
        let context = try JSONDecoder().decode(Asked.self, from: Data(asked.utf8)).context
        XCTAssertEqual(context.caller, "page")
        XCTAssertEqual(context.page, page)
        XCTAssertFalse(asked.contains("transport_key"), asked)
        engine.answer(2, #""result":{}"#)
        _ = try await answer
    }

    func testAnErrorIsThrownWithItsDetails() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let error = try await failure(of: session, engine, #""error":{"code":"busy","message":"Busy","data":{"name":"x"}}"#)
        XCTAssertEqual(error as? CoreError, CoreError(code: "busy", message: "Busy"))
        XCTAssertEqual((error as? CoreError)?.details(), Name(name: "x"))
        let plain = try await failure(of: session, engine, #""error":{"code":"busy","message":"Busy"}"#)
        XCTAssertNil((plain as? CoreError)?.details(Name.self))
    }

    /// A change whose answer didn't fit is no success, though it is a result.
    func testAnUnknownStateIsAnError() async throws {
        nonisolated struct Unknown: Decodable, Equatable { let reread: Name }
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let answer = #""result":{"reply_too_large":true,"state":"unknown","reread":{"name":"x"}}"#
        let error = try await failure(of: session, engine, answer) as? CoreError
        XCTAssertEqual(error?.code, CoreError.stateUnknown)
        XCTAssertEqual(error?.details(), Unknown(reread: Name(name: "x")))
    }

    func testAnAnswerOfAnotherShapeFailsOnlyItsCaller() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let asked = Task { () -> Name in try await session.request("a", deadline: .vault) }
        engine.answer(try await engine.request("a"), #""result":null"#)
        let result = await asked.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is DecodingError) }
        let again = Task { () -> Name? in try await session.request("a", deadline: .vault) }
        engine.answer(try await engine.request("a"), #""result":null"#)
        let null = try await again.value
        XCTAssertNil(null)
    }

    func testCancellingATaskCancelsItsRequest() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let asked = Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        let id = try await engine.request("a")
        asked.cancel()
        let cancel = try await engine.next()
        XCTAssertEqual(cancel, #"{"type":"cancel","id":\#(id)}"#)
        engine.answer(id, #""error":{"code":"cancelled","message":"Cancelled"}"#)
        await assertCancelled(asked)
        // The engine was done with it before it heard.
        let done = Task { () -> Name in try await session.request("a", deadline: .vault) }
        let second = try await engine.request("a")
        done.cancel()
        _ = try await engine.next()
        engine.answer(second, #""result":{"name":"x"}"#)
        let name = try await done.value
        XCTAssertEqual(name, Name(name: "x"))
    }

    func testACancelledTaskAsksNothing() async throws {
        /// Cancels whoever sends it, once that is under way.
        nonisolated struct Late: Encodable {
            func encode(to encoder: Encoder) throws { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let engine = ScriptedEngine()
        let session = try await engine.session()
        await assertCancelled(Task { () -> Nothing in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.request("a", deadline: .vault)
        })
        await assertCancelled(Task { () -> Nothing in try await session.request("a", Late(), deadline: .vault) })
        // Not even one that waits its turn behind another.
        engine.holdWrites(from: CoreFrame.message)
        async let first: Nothing = session.request("b", deadline: .vault)
        try await engine.isHolding()
        let second = Task { () -> Nothing in try await session.request("c", deadline: .vault) }
        try await waitUntil { await session.outbox.waiting == 1 }
        second.cancel()
        await assertCancelled(second)
        engine.releaseWrites()
        engine.answer(try await engine.request("b"), #""result":{}"#)
        _ = try await first
        try await assertAnswers(session, engine)
    }

    func testTooManyRequestsAreRefusedHere() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let asked = (0..<CoreSession.maxPending).map { _ in
            Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        }
        for _ in asked { _ = try await engine.next() }
        await assertThrows(code: "busy") { let _: Nothing = try await session.request("b", deadline: .vault) }
        await assertThrows(code: "too_large") {
            let long = String(repeating: "x", count: CoreFrame.maxPayload)
            let _: Nothing = try await session.request("b", Name(name: long), deadline: .vault)
        }
        engine.end(.closed)
        for asked in asked { await assertThrows(CoreEnd.closed) { _ = try await asked.value } }
    }

    /// Foundation reads 512 levels. What is deeper than that fails its
    /// reader, not the run.
    func testADeepAnswerFailsOnlyItsCaller() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        func nested(_ depth: Int) -> String {
            String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        }
        nonisolated struct Read: Decodable { let result: Deep }
        for (depth, isRead) in [(511, true), (600, false)] {
            let asked = Task { () -> Read in try await session.request("a", deadline: .vault) }
            engine.answer(try await engine.request("a"), #""result":{"result":\#(nested(depth))}"#)
            switch await asked.result {
            case .success(let read): XCTAssertTrue(isRead); XCTAssertEqual(read.result.depth, depth)
            case .failure(let error): XCTAssertFalse(isRead); XCTAssertTrue(error is DecodingError, "\(error)")
            }
        }
        try await assertAnswers(session, engine)
    }

    func testAMessagesMembersAreFoundWhateverIsInThem() throws {
        let members = try CoreMembers(Data(#"""
         { "a" : "x\"}]\\" , "b":[{"c":[1,"]"]},{}], "d\u0065":-1.5e3,"f":null, "g" : {} }
        """#.utf8))
        XCTAssertEqual(members.values.mapValues { String(decoding: $0, as: UTF8.self) }, [
            "a": #""x\"}]\\""#, "b": #"[{"c":[1,"]"]},{}]"#, "de": "-1.5e3", "f": "null", "g": "{}",
        ])
        XCTAssertEqual(try members.read("a"), #"x"}]\"#)
        XCTAssertEqual(try CoreMembers(Data(" {} ".utf8)).values, [:])
        for broken in [
            "", " ", "{", "[]", "{}x", "{}{}", #"{"a"}"#, #"{"a":}"#, #"{"a":1,}"#, #"{"a":1"b":2}"#, #"{"a":1,"a":2}"#,
            #"{"a":"x}"#, #"{"a":"x\"}"#, #"{"a":[1}"#, #"{"a":[1,2"#, #"{a:1}"#, "{\"a\":[\u{1}", "{\"a\":1]",
        ] {
            XCTAssertThrowsError(try CoreMembers(Data(broken.utf8)), broken)
        }
        for value in ["0", "-0.5E+10", "10e-1", "[ ]", "[[],{}]", #"[true,{"b":[null,"]"]}]"#] {
            XCTAssertEqual(try CoreMembers(Data(#"{"a":\#(value)}"#.utf8)).values, ["a": Data(value.utf8)])
        }
        for broken in [
            "[1,]", "[,1]", "[1 2]", "[1:2]", #"{"b":1,}"#, #"{"b"}"#, #"{"b" 1}"#, #"{1:1}"#, #"{"b":[}]"#,
            "01", "-", "+1", "1.", ".5", "1e", "NaN", "tru", "truefalse", "nullx",
            #""\q""#, #""\u12g4""#, #""\u12""#, #""\\\""#, "\"\n\"", "\"12345678\t\"", "\"1234567\u{1f}\"", #"{"\x":1}"#,
        ] {
            for json in [#"{"a":\#(broken)}"#, #"{"a":[\#(broken)]}"#] {
                XCTAssertThrowsError(try CoreMembers(Data(json.utf8)), json)
            }
        }
    }

    func testWhatIsInAString() throws {
        for value in [#""\"\\\/\b\f\n\r\t\uD83E\udd8a""#, "\"\u{7f}é🦊 \u{80}\"", #""""#, "\"\(String(repeating: "~ ", count: 9))\""] {
            XCTAssertEqual(try CoreMembers(Data(#"{"a":\#(value)}"#.utf8)).values, ["a": Data(value.utf8)])
        }
        for bytes in [[0xff], [0xc3], [0xed, 0xa0, 0x80], [0xc0, 0xaf]] as [[UInt8]] {
            XCTAssertThrowsError(try CoreMembers(Data(#"{"a":""#.utf8) + bytes + Data(#""}"#.utf8)), "\(bytes) isn't UTF-8")
        }
    }

    // MARK: - Large answers

    func testALargeAnswerArrivesInFragments() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        for _ in 0..<2 {
            let asked = Task { () -> Name in try await session.request("a", deadline: .vault) }
            let id = try await engine.request("a")
            let name = String(repeating: "x", count: CoreFrame.maxPayload * 2)
            engine.send(fragments: #"{"type":"response","id":\#(id),"result":{"name":"\#(name)"}}"#, of: id)
            let answered = try await asked.value
            XCTAssertEqual(answered.name, name)
            let credit = try await engine.nextFrame()
            XCTAssertEqual(credit, CoreFrame(kind: CoreFrame.credit, payload: Data()))
        }
    }

    /// What arrives in fragments is checked as any message is: nobody gets
    /// another's answer.
    func testFragmentsOfSomethingElseEndTheRun() async throws {
        for json in [
            #"{"type":"response","id":3,"result":{}}"#,
            #"{"type":"event","event":"x","id":2,"result":{}}"#,
            #"{"type":"response","id":2}"#,
        ] {
            let engine = ScriptedEngine()
            let session = try await engine.session()
            let asked = (0..<2).map { _ in
                Task { () -> Nothing in try await session.request("a", deadline: .vault) }
            }
            for _ in asked { _ = try await engine.next() }
            engine.send(fragments: json, of: 2)
            for asked in asked { await assertThrows(CoreEnd.protocolError) { _ = try await asked.value } }
            XCTAssertTrue(engine.unread.isEmpty, "no credit for it")
        }
    }

    /// The engine may begin the next only once it can have the credit.
    func testAnAnswerBegunWithoutCreditEndsTheRun() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let first = Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        let second = Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        let ids = [try await engine.request("a"), try await engine.request("a")]
        engine.holdWrites(from: CoreFrame.message)
        async let third: Nothing = session.request("b", deadline: .vault)
        try await engine.isHolding()
        engine.send(fragments: #"{"type":"response","id":\#(ids[0]),"result":{}}"#, of: ids[0])
        engine.send(CoreFrame.begin, Data(#"{"id":\#(ids[1]),"bytes":9}"#.utf8))
        let end = await session.ended()
        XCTAssertEqual(end, .protocolError)
        engine.releaseWrites()
        _ = await (first.result, second.result, try? third)
    }

    // MARK: - Doing what the engine asks

    func testTheAppDoesWhatTheEngineAsks() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session([
            "shell.echo": { try $0.params(Name.self) },
            "shell.refuse": { _ in throw CoreRefusal.staleGeneration },
            "shell.fail": { _ in throw URLError(.badURL) },
        ])
        engine.ask(1, "shell.echo", #"{"name":"a/b"}"#)
        let echo = try await engine.next()
        XCTAssertTrue(echo.contains(#""result":{"name":"a/b"}"#), echo)
        for (id, method, answer) in [
            (2, "shell.refuse", #""error":{"code":"stale_generation","message":"stale_generation"}"#),
            (5, "shell.fail", #""error":{"code":"network","message":"network"}"#),
            (6, "shell.other", #""error":{"code":"refused","message":"refused"}"#),
        ] {
            engine.ask(id, method)
            let reply = try await engine.next()
            XCTAssertEqual(reply, #"{"type":"response","id":\#(id),\#(answer)}"#)
        }
        await session.close()
    }

    func testTheEngineCancelsWhatItAsked() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session([
            "shell.wait": { _ in
                try await Task.sleep(for: .seconds(60))
                return Nothing()
            },
        ])
        engine.ask(1, "shell.wait")
        engine.message(#"{"type":"cancel","id":1}"#)
        let reply = try await engine.next()
        XCTAssertEqual(reply, #"{"type":"response","id":1,"error":{"code":"cancelled","message":"cancelled"}}"#)
        engine.message(#"{"type":"cancel","id":1}"#) // too late, and harmless
        try await assertAnswers(session, engine)
    }

    /// One large reply at a time, and small frames before its next fragment.
    func testLargeRepliesWaitForCreditAndLetOthersPass() async throws {
        let engine = ScriptedEngine()
        let size = CoreFrame.maxPayload * 2
        let session = try await engine.session([
            "shell.large": { _ in String(repeating: "y", count: size) },
            "shell.huge": { _ in String(repeating: "z", count: CoreFrame.maxMessage) },
        ])
        engine.ask(1, "shell.huge")
        let huge = try await engine.next()
        XCTAssertEqual(huge, #"{"type":"response","id":1,"error":{"code":"too_large","message":"too_large"}}"#)

        engine.holdWrites(from: CoreFrame.fragment)
        engine.ask(2, "shell.large")
        let begin = try await engine.nextFrame()
        XCTAssertEqual(begin.kind, CoreFrame.begin)
        let bytes = try CoreFrame.Begin(begin.payload)
        XCTAssertEqual(bytes.id, 2)
        try await engine.isHolding()
        async let asked: Nothing = session.request("a", deadline: .vault)
        try await waitUntil { await session.outbox.waiting == 1 }
        engine.releaseWrites()

        let first = try await engine.nextFrame()
        XCTAssertEqual(first.kind, CoreFrame.fragment)
        let passed = try await engine.request("a")
        let whole = try await engine.fragments(after: first.payload)
        XCTAssertEqual(whole.count, bytes.bytes)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: whole) as? [String: Any])
        XCTAssertEqual((reply["result"] as? String)?.count, size)

        // The next two wait for the credit. One is cancelled meanwhile.
        engine.ask(3, "shell.large")
        try await waitUntil { await session.outbox.bytes > size }
        engine.ask(4, "shell.large")
        try await waitUntil { await session.outbox.bytes > size * 2 }
        XCTAssertTrue(engine.unread.isEmpty)
        engine.message(#"{"type":"cancel","id":3}"#)
        let cancelled = try await engine.next()
        XCTAssertEqual(cancelled, #"{"type":"response","id":3,"error":{"code":"cancelled","message":"cancelled"}}"#)
        engine.send(CoreFrame.credit, Data())
        let next = try await engine.nextFrame()
        XCTAssertEqual(try CoreFrame.Begin(next.payload).id, 4)
        engine.answer(passed, #""result":{}"#)
        _ = try await asked
        await session.close()
    }

    /// What is done all the same after it was cancelled isn't sent: others
    /// may wait behind it for the credit.
    func testALargeReplyNobodyWantsIsntSent() async throws {
        let engine = ScriptedEngine()
        let (begun, done) = (Gate(), Gate())
        let session = try await engine.session([
            "shell.large": { _ in String(repeating: "y", count: CoreFrame.maxPayload) },
            "shell.late": { _ in
                begun.open()
                await done.wait()
                return String(repeating: "y", count: CoreFrame.maxPayload)
            },
        ])
        engine.ask(1, "shell.large")
        _ = try await engine.fragments()
        engine.ask(2, "shell.late")
        await begun.wait() // or it is refused at once
        engine.message(#"{"type":"cancel","id":2}"#)
        try await assertAnswers(session, engine) // so it has the cancel
        done.open()
        let cancelled = try await engine.next()
        XCTAssertEqual(cancelled, #"{"type":"response","id":2,"error":{"code":"cancelled","message":"cancelled"}}"#)
        await session.close()
    }

    /// A reply counts until its last byte has left.
    func testRepliesThatDontFitInMemoryAreBusy() async throws {
        for held in [CoreFrame.begin, CoreFrame.last] {
            let engine = ScriptedEngine()
            let size = 20 << 20
            let session = try await engine.session(["shell.large": { _ in String(repeating: "y", count: size) }])
            engine.holdWrites(from: held)
            engine.ask(1, "shell.large")
            try await engine.isHolding()
            for id in 2...3 {
                engine.ask(id, "shell.large")
                try await waitUntil { await session.outbox.bytes > size * id }
            }
            engine.ask(4, "shell.large")
            try await waitUntil { await session.outbox.waiting == 1 }
            engine.releaseWrites()
            var latest: [UInt8: CoreFrame] = [:]
            while latest[CoreFrame.message] == nil || latest[CoreFrame.last] == nil {
                let frame = try await engine.nextFrame()
                latest[frame.kind] = frame
            }
            let busy = latest[CoreFrame.message].map { String(decoding: $0.payload, as: UTF8.self) }
            XCTAssertEqual(busy, #"{"type":"response","id":4,"error":{"code":"busy","message":"busy"}}"#)
            try await waitUntil { await session.outbox.bytes < size * 3 }
            await session.close()
        }
    }

    /// Small messages go first, but not for ever.
    func testAStartedReplyHasItsTurn() throws {
        var outbox = CoreOutbox()
        outbox.append(reply: Data(count: CoreFrame.maxPayload + 1), to: 1)
        XCTAssertEqual(outbox.next()?.kind, CoreFrame.begin)
        var before = 0
        outbox.append(CoreFrame.message, Data())
        while outbox.next()?.kind == CoreFrame.message, before < 1000 {
            before += 1
            outbox.append(CoreFrame.message, Data())
        }
        XCTAssertEqual(before, CoreOutbox.maxBurst)
        XCTAssertEqual(outbox.next()?.kind, CoreFrame.message)
        // One without credit has no turn to take.
        outbox = CoreOutbox()
        for id in 1...2 as ClosedRange<UInt64> { outbox.append(reply: Data(count: CoreFrame.maxPayload + 1), to: id) }
        for kind in [CoreFrame.begin, CoreFrame.fragment, CoreFrame.last] { XCTAssertEqual(outbox.next()?.kind, kind) }
        XCTAssertNil(outbox.next())
        for _ in 0...CoreOutbox.maxBurst {
            outbox.append(CoreFrame.message, Data())
            XCTAssertEqual(outbox.next()?.kind, CoreFrame.message)
        }
    }

    func testEventsAreHeardInTheirOrder() async throws {
        let engine = ScriptedEngine()
        let (events, feed) = AsyncStream.makeStream(of: CoreEvent.self)
        let session = try await engine.session(events: feed)
        for number in 1...3 {
            engine.message(#"{"type":"event","event":"a.\#(number)","data":{"name":"\#(number)"}}"#)
        }
        engine.message(#"{"type":"event","event":"b"}"#)
        engine.end(.closed)
        engine.message(#"{"type":"event","event":"late"}"#)
        var heard: [CoreEvent] = []
        for await event in events { heard.append(event) }
        let end = await session.ended()
        XCTAssertEqual(end, .closed)
        XCTAssertEqual(heard.map(\.name), ["a.1", "a.2", "a.3", "b"])
        XCTAssertEqual(heard.map { $0.data(Name.self)?.name }, ["1", "2", "3", nil])
    }

    // MARK: - The end

    func testTheEndFailsWhatWaits() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let asked = Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        _ = try await engine.next()
        engine.end(.failed)
        await assertThrows(CoreEnd.failed) { _ = try await asked.value }
        await assertThrows(CoreEnd.failed) { let _: Nothing = try await session.request("b", deadline: .vault) }
        let end = await session.ended()
        XCTAssertEqual(end, .failed)
    }

    /// Asked to end, the engine may still answer. It starts nothing new, and
    /// a failure of its own is what the run ended with.
    func testWhatArrivesWhileClosing() async throws {
        let engine = ScriptedEngine(closes: false)
        let session = try await engine.session(["shell.ask": { _ in try await Task.sleep(for: .seconds(60)); return Nothing() }])
        let whole = Task { () -> Name in try await session.request("a", deadline: .vault) }
        let first = try await engine.request("a")
        let split = Task { () -> Name in try await session.request("b", deadline: .vault) }
        let second = try await engine.request("b")
        let never = Task { () -> Name in try await session.request("c", deadline: .vault) }
        _ = try await engine.request("c")
        let ends = [Task { await session.close() }, Task { await session.close() }]
        try await engine.isClosed()
        await assertThrows(CoreEnd.closed) { let _: Nothing = try await session.request("d", deadline: .vault) }
        engine.ask(1, "shell.ask")
        engine.send(CoreFrame.credit, Data())
        engine.answer(first, #""result":{"name":"x"}"#)
        engine.send(fragments: #"{"type":"response","id":\#(second),"result":{"name":"y"}}"#, of: second)
        let names = try await [whole.value, split.value]
        XCTAssertEqual(names, [Name(name: "x"), Name(name: "y")])
        let serving = await session.serving
        XCTAssertTrue(serving.isEmpty)
        engine.end(.storage)
        await assertThrows(CoreEnd.storage) { _ = try await never.value }
        for end in ends {
            let end = await end.value
            XCTAssertEqual(end, .storage)
        }
        try await assertStopsReading(session.reader)
    }

    /// An engine that is asked to end lets go of whoever waits to send.
    func testClosingWhileAWriteIsStuck() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        engine.holdWrites(from: CoreFrame.message)
        let asked = (0..<2).map { _ in
            Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        }
        try await engine.isHolding()
        try await waitUntil { await session.outbox.waiting == 1 }
        let end = await session.close()
        XCTAssertEqual(end, .closed)
        for asked in asked { await assertThrows(CoreEnd.closed) { _ = try await asked.value } }
        try await assertStopsReading(session.reader)
        XCTAssertEqual(engine.sentWhileClosed, 1)
    }

    func testWhatBreaksTheProtocolEndsTheRun() async throws {
        let broken: [(UInt8, String)] = [
            (CoreFrame.message, #"{"type":"response","id":99,"result":{}}"#),
            (CoreFrame.message, #"{"type":"response","id":2}"#),
            (CoreFrame.message, #"{"type":"response","id":2,"result":{},"error":{"code":"busy","message":""}}"#),
            (CoreFrame.message, #"{"type":"response","id":2,"error":{"code":"busy"}}"#),
            (CoreFrame.message, #"{"type":"response","result":{}}"#),
            (CoreFrame.message, #"{"type":"response","id":2,"result":{"a":[1,]}}"#),
            (CoreFrame.message, #"{"type":"response","id":2,"result":{"a":"\q"}}"#),
            (CoreFrame.message, "[]"),
            (CoreFrame.message, #"{"type":"request","id":2}"#),
            (CoreFrame.message, #"{"type":"request","id":0,"method":"shell.echo","params":{}}"#),
            (CoreFrame.message, #"{"type":"request","id":1,"method":"shell.echo","params":{}}"#), // used
            (CoreFrame.begin, #"{"id":99,"bytes":5}"#),
            (CoreFrame.begin, #"{"id":2,"bytes":5,"more":1}"#),
            (CoreFrame.begin, #"{"id":2,"bytes":33554433}"#),
            (CoreFrame.fragment, "x"),
            (CoreFrame.credit, ""),
            (0x02, "x"),
        ]
        for (kind, payload) in broken {
            let engine = ScriptedEngine()
            let session = try await engine.session(["shell.echo": { _ in Nothing() }])
            engine.ask(1, "shell.echo")
            _ = try await engine.next()
            let asked = Task { () -> Nothing in try await session.request("a", deadline: .vault) }
            _ = try await engine.next()
            engine.send(kind, Data(payload.utf8))
            await assertThrows(CoreEnd.protocolError) { _ = try await asked.value }
            let end = await session.ended()
            XCTAssertEqual(end, .protocolError, payload)
        }
    }

    /// The engine's clock starts when a lookup arrives, and its answer takes
    /// a while to get here.
    @MainActor
    func testALookupThatIsAnsweredTooLate() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let stack = try ChainStackBundle()
        let naming = CoreNaming(
            runtime: CoreRuntime { _, _ in session },
            configure: { NameResolver.configuration(settings: stack.settings, chains: stack.chainStore, endpoints: $0) },
            availability: { .init(ready: false, enabled: false) }, deadline: .milliseconds(300)
        )
        nonisolated struct Subject: Encodable { let name = "site.eth" }
        let caller = Task { () -> CoreNaming.Answer<Nothing> in
            try await naming.lookup("naming.resolve_content", Subject(), in: .ens)
        }
        engine.answer(try await engine.request("naming.configure"), #""result":{"ens":1,"tezos":1,"lifecycle":1}"#)
        engine.answer(try await engine.request("naming.availability"), #""result":{"lifecycle":2}"#)
        let id = try await engine.request("naming.resolve_content")
        switch await caller.result {
        case .success: XCTFail("found")
        case .failure(let failure as CoreNaming.Failure):
            XCTAssertEqual(failure.message, CoreNaming.Failure.tookTooLong.message)
        case .failure(let error): XCTFail("\(error)")
        }
        // The engine is told, and may still answer.
        let cancel = try await engine.next()
        XCTAssertEqual(cancel, #"{"type":"cancel","id":\#(id)}"#)
        engine.answer(id, #""result":{"generations":{"ens":1,"tezos":1,"lifecycle":2},"attempts":1,"result":{}}"#)
        try await assertAnswers(session, engine)
    }

    /// The answer comes in time, and then the settings take too long to read.
    @MainActor
    func testALookupThatIsSettledTooLate() async throws {
        let engine = ScriptedEngine()
        let session = try await engine.session()
        let stack = try ChainStackBundle()
        final class Answered { var isOn = false }
        let answered = Answered()
        let naming = CoreNaming(
            runtime: CoreRuntime { _, _ in session },
            configure: {
                if answered.isOn { Thread.sleep(forTimeInterval: 1.2) }
                return NameResolver.configuration(settings: stack.settings, chains: stack.chainStore, endpoints: $0)
            },
            availability: { .init(ready: false, enabled: false) }, deadline: .seconds(1)
        )
        nonisolated struct Subject: Encodable { let name = "site.eth" }
        let caller = Task { () -> CoreNaming.Answer<Nothing> in
            try await naming.lookup("naming.resolve_content", Subject(), in: .ens)
        }
        engine.answer(try await engine.request("naming.configure"), #""result":{"ens":1,"tezos":1,"lifecycle":1}"#)
        engine.answer(try await engine.request("naming.availability"), #""result":{"lifecycle":2}"#)
        let id = try await engine.request("naming.resolve_content")
        answered.isOn = true
        engine.answer(id, #""result":{"generations":{"ens":1,"tezos":1,"lifecycle":2},"attempts":1,"result":{}}"#)
        do {
            _ = try await caller.value
            XCTFail("found")
        } catch let failure as CoreNaming.Failure {
            XCTAssertEqual(failure.message, CoreNaming.Failure.tookTooLong.message)
        }
        await session.close()
    }

    func testAHangIsNoticed() async throws {
        let engine = ScriptedEngine(closes: false)
        let session = try await engine.session(tick: .milliseconds(2))
        await assertThrows(CoreEnd.hung) { let _: Nothing = try await session.request("a", deadline: .immediate) }
        let end = await session.ended()
        XCTAssertEqual(end, .hung)
        try await assertStopsReading(session.reader)
    }

    /// The time a user takes to answer a prompt isn't the engine's.
    func testAPromptStopsItsRequestsClock() async throws {
        let engine = ScriptedEngine(closes: false)
        let answered = Gate()
        let session = try await engine.session(
            ["approval.request": { _ in
                await answered.wait()
                return Nothing()
            }],
            tick: .milliseconds(1)
        )
        let asked = Task { () -> Nothing in try await session.request("a", deadline: .steps) }
        let id = try await engine.request("a")
        engine.ask(1, "approval.request")
        // More ticks than the request has.
        try await waitUntil { await session.ticks > 300 }
        answered.open()
        _ = try await engine.next()
        engine.answer(id, #""result":{}"#)
        _ = try await asked.value
        let hangs = Task { () -> Nothing in try await session.request("a", deadline: .steps) }
        await assertThrows(CoreEnd.hung) { _ = try await hangs.value }
    }

    func testAnEngineThatNeverEndsIsNoticed() async throws {
        let engine = ScriptedEngine(closes: false)
        let session = try await engine.session(tick: .milliseconds(2))
        let end = await session.close()
        XCTAssertEqual(end, .hung)
    }

    func testDroppingASessionEndsItsEngineAndWhatItDid() async throws {
        let engine = ScriptedEngine()
        let (started, stopped, released) = (Gate(), Gate(), Gate())
        var session: CoreSession? = try await engine.session(
            [
                "shell.wait": { _ in
                    started.open()
                    defer { stopped.open() }
                    try await Task.sleep(for: .seconds(60))
                    return Nothing()
                },
                // Ignores that it is cancelled.
                "shell.stuck": { _ in
                    await released.wait()
                    return Nothing()
                },
            ],
            tick: .milliseconds(2)
        )
        engine.ask(1, "shell.wait")
        engine.ask(2, "shell.stuck")
        try await assertAnswers(session!, engine)
        try await waitUntil { started.isOpen }
        let reader = await session!.reader
        weak let gone = session
        session = nil
        try await engine.isClosed()
        XCTAssertNil(gone)
        try await waitUntil { stopped.isOpen }
        try await assertStopsReading(reader)
        released.open()
    }

    func testAnotherProtocolIsRefused() async throws {
        for hello in [
            #""result":{"protocol":3,"core_version":"9","capabilities":["fragments","streams"],"old_app":"done"}"#,
            #""result":{"protocol":2,"core_version":"9","capabilities":["fragments"],"old_app":"done"}"#,
            #""result":{"protocol":2,"core_version":"9","capabilities":["fragments","streams"]}"#,
            #""result":{}"#,
            #""error":{"code":"protocol_mismatch","message":""}"#,
        ] {
            let engine = ScriptedEngine(hello: hello)
            await assertThrows(CoreEnd.protocolError) { _ = try await engine.session() }
            XCTAssertTrue(engine.hasClosed)
        }
    }

    // MARK: - The engine itself

    private func profile() -> CoreProfile {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "core-\(UUID().uuidString)", directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return CoreProfile(root: root, swarmFolder: root.appending(path: "swarm"), hasOldApp: false)
    }

    func testTheRealEngineRunsEndsAndRunsAgain() async throws {
        let profile = profile()
        for _ in 0..<2 {
            let session = try await CoreSession.open(profile, appVersion: "test", handlers: [:])
            await assertThrows(CoreStartError.running) {
                _ = try await CoreSession.open(profile, appVersion: "test", handlers: [:])
            }
            await assertIsAlive(session)
            await assertThrows(code: "unknown_method") {
                let _: Nothing = try await session.request("no.such", deadline: .immediate)
            }
            let end = await session.close()
            XCTAssertEqual(end, .closed)
        }
    }

    /// Answers of every size, from the app and back, and what the app may
    /// answer instead. A body whose base64 has slashes is one the engine
    /// takes only as it is.
    func testTheRealEngineReadsTheChainThroughTheApp() async throws {
        nonisolated struct Ask: Decodable { let body: String }
        nonisolated struct Call: Decodable { let id: Int; let method: String }
        nonisolated struct Reply: Encodable { let status = 200; let body: String }
        nonisolated struct Read: Decodable { let result: String }
        nonisolated struct DeepRead: Decodable { let result: Deep }
        nonisolated struct Failure: Error {}
        let session = try await CoreSession.open(profile(), appVersion: "test", handlers: [
            "shell.rpc": { request in
                let call = try JSONDecoder().decode(Call.self, from: Data(try request.params(Ask.self).body.utf8))
                let result = switch call.method {
                case "eth_chainId": #""0x1""#
                case "eth_getBlockByNumber": "\"\(String(repeating: "?", count: 3 << 20))\""
                // As deep as the engine takes.
                case "eth_getBlockByHash": String(repeating: "[", count: 511) + String(repeating: "]", count: 511)
                case "eth_gasPrice": throw Failure()
                default: #""???""#
                }
                let body = #"{"jsonrpc":"2.0","id":\#(call.id),"result":\#(result)}"#
                return Reply(body: Data(body.utf8).base64EncodedString())
            },
        ])
        nonisolated struct Endpoint: Encodable { let endpoint = "e1"; let user_configured = false; let provider = 0 }
        nonisolated struct Quorum: Encodable { let k = 1; let m = 1; let timeout_ms = 5000 }
        nonisolated struct Chain: Encodable {
            let chain_id = 1; let display_name = "Ethereum"
            let read_order = ["direct"]; let broadcast_order = ["direct"]
            let quorum = Quorum(); let rpc = [Endpoint()]; let prover: String? = nil; let myotis = false
            enum Keys: CodingKey { case chain_id, display_name, read_order, broadcast_order, quorum, rpc, prover, myotis }
            func encode(to encoder: Encoder) throws {
                var members = encoder.container(keyedBy: Keys.self)
                try members.encode(chain_id, forKey: .chain_id)
                try members.encode(display_name, forKey: .display_name)
                try members.encode(read_order, forKey: .read_order)
                try members.encode(broadcast_order, forKey: .broadcast_order)
                try members.encode(quorum, forKey: .quorum)
                try members.encode(rpc, forKey: .rpc)
                try members.encodeNil(forKey: .prover)
                try members.encode(myotis, forKey: .myotis)
            }
        }
        nonisolated struct Chains: Encodable { let chains = [Chain()] }
        nonisolated struct Params: Encodable {
            let chain_id = 1; let method: String; let params: [String]
            let include_trust = false; let background = false; let profile = "default"; let deadline_ms = 60_000
        }
        let _: Nothing = try await session.request("chain.configure", Chains(), as: .shell, deadline: .immediate)
        for (method, count) in [("eth_blockNumber", 3), ("eth_getBlockByNumber", 3 << 20)] {
            let read: Read = try await session.request(
                "chain.request", Params(method: method, params: ["latest"]), deadline: .session(60_000)
            )
            XCTAssertEqual(read.result, String(repeating: "?", count: count))
        }
        let deep: DeepRead = try await session.request(
            "chain.request", Params(method: "eth_getBlockByHash", params: ["0x"]), deadline: .session(60_000)
        )
        XCTAssertEqual(deep.result.depth, 511)
        do {
            let _: Read = try await session.request(
                "chain.request", Params(method: "eth_gasPrice", params: []), deadline: .session(60_000)
            )
            XCTFail("nothing thrown")
        } catch { XCTAssertTrue(error is CoreError, "\(error)") }
        await assertIsAlive(session)
        await session.close()
    }

    // MARK: - Asserting

    private func assertStopsReading(_ reader: Task<Void, Never>?, line: UInt = #line) async throws {
        let reader = try XCTUnwrap(reader, line: line)
        let hasStopped = Gate()
        Task {
            await reader.value
            hasStopped.open()
        }
        try await waitUntil(line: line) { hasStopped.isOpen }
    }

    private func assertIsAlive(_ session: CoreSession, line: UInt = #line) async {
        nonisolated struct Status: Decodable { let exists: Bool }
        do {
            let status: Status = try await session.request("vault.status", deadline: .immediate)
            XCTAssertFalse(status.exists, line: line)
        } catch { XCTFail("\(error)", line: line) }
    }

    private func assertAnswers(_ session: CoreSession, _ engine: ScriptedEngine, line: UInt = #line) async throws {
        let asked = Task { () -> Name in try await session.request("alive", deadline: .vault) }
        engine.answer(try await engine.request("alive"), #""result":{"name":"x"}"#)
        let name = try await asked.value
        XCTAssertEqual(name, Name(name: "x"), line: line)
    }

    private func failure(of session: CoreSession, _ engine: ScriptedEngine, _ outcome: String) async throws -> Error? {
        let asked = Task { () -> Nothing in try await session.request("a", deadline: .vault) }
        engine.answer(try await engine.request("a"), outcome)
        if case .failure(let error) = await asked.result { return error }
        return nil
    }

    private func assertCancelled(_ task: Task<some Sendable, Error>, line: UInt = #line) async {
        do {
            _ = try await task.value
            XCTFail("not cancelled", line: line)
        } catch { XCTAssertTrue(error is CancellationError, "\(error)", line: line) }
    }

    private func assertThrows<E: Error & Equatable>(
        _ expected: E, line: UInt = #line, _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("nothing thrown", line: line)
        } catch { XCTAssertEqual(error as? E, expected, line: line) }
    }

    private func assertThrows(code: String, line: UInt = #line, _ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("nothing thrown", line: line)
        } catch { XCTAssertEqual((error as? CoreError)?.code, code, line: line) }
    }
}

private nonisolated func waitUntil(
    line: UInt = #line, _ holds: () async -> Bool
) async throws {
    for _ in 0..<5000 {
        if await holds() { return }
        try await Task.sleep(for: .milliseconds(2))
    }
    XCTFail("never came true", line: line)
    throw NeverCame()
}

private nonisolated struct NeverCame: Error {}

/// Lets nobody through before it is opened, cancelled or not.
private nonisolated final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    var isOpen: Bool { lock.withLock { opened } }
    func open() { lock.withLock { opened = true } }
    func wait() async {
        while !isOpen { await Task { try? await Task.sleep(for: .milliseconds(2)) }.value }
    }
}

/// An array of arrays of … .
private nonisolated struct Deep: Decodable {
    let depth: Int
    init(from decoder: Decoder) throws {
        var array = try decoder.unkeyedContainer()
        depth = array.isAtEnd ? 1 : try array.decode(Deep.self).depth + 1
    }
}

/// An engine that does what a test says. It answers `core.hello` by itself.
/// What the app sends is read in its order.
private nonisolated final class ScriptedEngine: CoreLink, @unchecked Sendable {
    private let lock = NSCondition()
    private var frames: [CoreFrame] = []
    private var events: (@Sendable (CoreLinkEvent) -> Void)?
    private var closed = false
    private(set) var sentWhileClosed = 0
    private var heldKind: UInt8?
    private var isHeld = false
    private let closes: Bool
    private let hello: String

    init(
        closes: Bool = true,
        hello: String = #""result":{"protocol":2,"core_version":"1","capabilities":["fragments","streams"],"old_app":"open"}"#
    ) {
        self.closes = closes
        self.hello = hello
    }

    func session(
        _ handlers: [String: CoreSession.Handler] = [:], events: AsyncStream<CoreEvent>.Continuation? = nil,
        tick: Duration = .seconds(1)
    ) async throws -> CoreSession {
        let profile = CoreProfile(root: URL(filePath: "/x/"), swarmFolder: URL(filePath: "/x/swarm/"), hasOldApp: true)
        return try await CoreSession.open(
            profile, appVersion: "test", handlers: handlers, events: events, tick: tick
        ) { events in
            self.lock.withLock { self.events = events }
            return self
        }
    }

    // CoreLink

    func send(kind: UInt8, _ payload: Data) {
        if kind == CoreFrame.message, let hello = Self.object(payload), hello["method"] as? String == "core.hello" {
            let params = hello["params"] as? [String: Any]
            XCTAssertEqual(params?["grant_root"] as? String, "/x/freedom")
            XCTAssertEqual(params?["swarm_dir"] as? String, "/x/swarm")
            XCTAssertEqual(params?["old_app"] as? Bool, true)
            answer(1, self.hello)
            return
        }
        lock.withLock {
            while kind == heldKind, !closed {
                isHeld = true
                lock.wait()
            }
            isHeld = false
            guard !closed else { return sentWhileClosed += 1 }
            frames.append(CoreFrame(kind: kind, payload: Data(payload)))
        }
    }

    func close() {
        lock.withLock {
            closed = true
            lock.broadcast()
        }
        if closes { end(.closed) }
    }

    // The engine's side

    func send(_ kind: UInt8, _ payload: Data) {
        lock.withLock { events }?(.frame(kind: kind, payload: payload))
    }
    func message(_ json: String) { send(CoreFrame.message, Data(json.utf8)) }
    func answer(_ id: UInt64, _ outcome: String) { message(#"{"type":"response","id":\#(id),\#(outcome)}"#) }
    func ask(_ id: Int, _ method: String, _ params: String = "{}") {
        message(#"{"type":"request","id":\#(id),"method":"\#(method)","params":\#(params)}"#)
    }
    func send(fragments json: String, of id: UInt64) {
        let message = Data(json.utf8)
        send(CoreFrame.begin, Data(#"{"id":\#(id),"bytes":\#(message.count)}"#.utf8))
        for start in stride(from: 0, to: message.count, by: CoreFrame.maxPayload) {
            let end = min(start + CoreFrame.maxPayload, message.count)
            send(end == message.count ? CoreFrame.last : CoreFrame.fragment, message.subdata(in: start..<end))
        }
    }
    func end(_ end: CoreEnd) { lock.withLock { events }?(.ended(end)) }

    /// Keeps the app's next frame of this kind waiting, as a full engine
    /// does, and everything behind it.
    func holdWrites(from kind: UInt8) { lock.withLock { heldKind = kind } }
    func isHolding() async throws { try await waitUntil { self.lock.withLock { self.isHeld } } }
    func releaseWrites() {
        lock.withLock {
            heldKind = nil
            lock.broadcast()
        }
    }

    // What the app did

    var hasClosed: Bool { lock.withLock { closed } }
    func isClosed() async throws { try await waitUntil { self.hasClosed } }
    var unread: [CoreFrame] { lock.withLock { frames } }

    func nextFrame() async throws -> CoreFrame {
        try await waitUntil { !self.unread.isEmpty }
        return lock.withLock { frames.removeFirst() }
    }

    /// A large reply, put together again. Nothing may come between.
    func fragments(after first: Data? = nil) async throws -> Data {
        if first == nil {
            let begin = try await nextFrame()
            XCTAssertEqual(begin.kind, CoreFrame.begin)
        }
        var whole = first ?? Data()
        while true {
            let part = try await nextFrame()
            guard [CoreFrame.fragment, CoreFrame.last].contains(part.kind) else { throw NeverCame() }
            whole.append(part.payload)
            guard whole.count <= CoreFrame.maxMessage else { throw NeverCame() }
            if part.kind == CoreFrame.last { return whole }
        }
    }

    func next() async throws -> String {
        let frame = try await nextFrame()
        XCTAssertEqual(frame.kind, CoreFrame.message)
        return String(decoding: frame.payload, as: UTF8.self)
    }

    /// The ID of the next message, a request of this method.
    func request(_ method: String) async throws -> UInt64 {
        let request = try await Self.object(Data(next().utf8))
        XCTAssertEqual(request?["method"] as? String, method)
        return request?["id"] as? UInt64 ?? 0
    }

    private static func object(_ payload: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    }
}
