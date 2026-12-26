import CoreKit
@testable import Freedom
import XCTest

/// `window.swarm` over the real engine and a scripted node: what a page may,
/// what the user is asked, and what becomes of the answer.
@MainActor
final class SwarmPagesTests: XCTestCase {
    private typealias Decision = CorePrompt.Decision

    private var phone: ScriptedPhone!
    private var node: ScriptedSwarm { phone.gateway }
    private let site = "https://app.example"
    private lazy var tab = Tab("https://app.example/x", 1)

    override func setUp() async throws { phone = try await ScriptedPhone() }

    override func tearDown() async throws {
        await phone.end()
        phone = nil
    }

    // MARK: - Asking

    private enum Answer: Equatable {
        case result(JSONValue)
        case error(Int, String, reason: String?)
    }

    private func ask(
        _ method: String, _ params: TypedValue = .init([:]), parts: [Data] = [], from tab: Tab? = nil
    ) async throws -> Answer {
        let answer = await withCheckedContinuation { done in
            phone.swarm.request("swarm_" + method, params, from: tab ?? self.tab) { part, from, count in
                parts[part].dropFirst(from).prefix(count)
            } answer: { done.resume(returning: $0) }
        }
        switch answer {
        case .result(let json):
            return .result(try XCTUnwrap(JSONDecoder().decode(TypedValue.self, from: json).plain))
        case .error(let refusal):
            return .error(refusal.code, refusal.message, reason: refusal.data?["reason"]?.string)
        }
    }

    private func result(
        _ method: String, _ params: TypedValue = .init([:]), parts: [Data] = [], from tab: Tab? = nil, line: UInt = #line
    ) async throws -> JSONValue {
        let answer = try await ask(method, params, parts: parts, from: tab)
        guard case .result(let result) = answer else { XCTFail("\(method): \(answer)", line: line); return .null }
        return result
    }

    private func eventually(_ note: String, line: UInt = #line, _ isSo: () -> Bool) async throws {
        for _ in 0..<200 where !isSo() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isSo(), note, line: line)
    }

    private func bytes(_ data: Data, part: Int? = nil) -> TypedValue {
        TypedValue(json: .object([
            "bytes": .number(Double(data.count)), "kind": "Uint8Array",
            part == nil ? "base64" : "part": part.map { .number(Double($0)) } ?? .string(data.base64EncodedString()),
        ]))
    }

    private func text(_ text: String) -> TypedValue {
        TypedValue(json: ["string_bytes": .number(Double(text.utf8.count)), "base64": .string(Data(text.utf8).base64EncodedString())])
    }

    private let yes: (SwarmQuestion?) -> CorePrompt.Decision = { _ in .approved([:]) }
    private let always: (SwarmQuestion?) -> CorePrompt.Decision = { _ in .approved(["alwaysAllow": true]) }
    private let no: (SwarmQuestion?) -> CorePrompt.Decision = { _ in .rejected }

    private func connect(_ tab: Tab? = nil) async throws {
        let tab = tab ?? self.tab
        tab.answers(yes)
        _ = try await result("requestAccess", from: tab)
        tab.answersNothing()
        tab.heard = []
    }

    // MARK: - Connecting

    func testASiteIsConnected() async throws {
        let other = Tab("https://app.example/y", 2), stranger = Tab("https://other.example", 3)
        // They have asked for something, so they hear.
        for tab in [other, stranger] { _ = try await ask("listFeeds", from: tab) }
        tab.answers(no)
        var answer = try await ask("requestAccess")
        XCTAssertEqual(answer, .error(4001, "User rejected Swarm access", reason: nil))
        answer = try await ask("publishData", .init(["data": text("x"), "contentType": .init("text/plain")]))
        XCTAssertEqual(answer, .error(4100, "Origin not authorized. Call swarm_requestAccess first.", reason: nil))

        tab.answers { question in
            XCTAssertEqual(question, .connect)
            return .approved([:])
        }
        let access = try await result("requestAccess")
        XCTAssertEqual(access["connected"], true)
        XCTAssertEqual(access["origin"], .string(site))
        try await eventually("both hear it") { !tab.heard.isEmpty && !other.heard.isEmpty }
        XCTAssertEqual(tab.heard, [.swarm("connect", ["origin": .string(site)])])
        XCTAssertEqual(other.heard, tab.heard)
        XCTAssertEqual(stranger.heard, [])
        try await eventually("it is in the list") { phone.swarmSites.all.map(\.origin) == [site] }

        // Nobody is asked, or told, again.
        tab.heard = []
        tab.answersNothing()
        _ = try await result("requestAccess")
        XCTAssertEqual(tab.heard, [])

        try await phone.swarmSites.disconnect(site)
        XCTAssertEqual(tab.heard, [.swarm("disconnect", ["origin": .string(site)])])
        XCTAssertEqual(other.heard.last, tab.heard.last)
        XCTAssertEqual(stranger.heard, [])
        XCTAssertEqual(phone.swarmSites.all, [])
    }

    func testAPageWithoutAnAddressOnlyReads() async throws {
        let blank = Tab("about:blank", 5)
        var answer = try await ask("requestAccess", from: blank)
        XCTAssertEqual(answer, .error(4100, "This page has no address to connect from yet", reason: "no_address"))
        answer = try await ask("readChunk", .init(["reference": .init(ScriptedSwarm.reference)]), from: blank)
        XCTAssertEqual(answer, .error(-32602, "Chunk not found: \(ScriptedSwarm.reference)", reason: "chunk_not_found"))
        XCTAssertEqual(node.seen, ["GET /node", "GET /chunks/\(ScriptedSwarm.reference)"])
        answer = try await ask("doSomething", from: blank)
        XCTAssertEqual(answer, .error(4200, "Unknown method: swarm_doSomething", reason: nil))
    }

    func testAPageIsToldWhetherTheNodeIsThere() async throws {
        var capabilities = try await result("getCapabilities")
        XCTAssertEqual(capabilities["canPublish"], false)
        XCTAssertEqual(capabilities["reason"], "not-connected")
        try await connect()
        capabilities = try await result("getCapabilities")
        XCTAssertEqual(capabilities["canPublish"], true)
        phone.world.whyNotPublishing = "no-usable-stamps"
        capabilities = try await result("getCapabilities")
        XCTAssertEqual(capabilities["reason"], "no-usable-stamps")
        // It says so at once, and doesn't wait for one on its way.
        phone.world.phase = .comingUp
        phone.world.whyNotPublishing = "node-not-ready"
        capabilities = try await result("getCapabilities")
        XCTAssertEqual(capabilities["reason"], "node-not-ready")
    }

    // MARK: - Publishing

    func testASiteMayPublishWhatTheUserAgreesTo() async throws {
        try await connect()
        let hello = TypedValue(["data": text("hello"), "contentType": .init("text/plain"), "name": .init("a.txt")])
        tab.answers(no)
        var answer = try await ask("publishData", hello)
        XCTAssertEqual(answer, .error(4001, "User rejected publish", reason: nil))
        XCTAssertEqual(node.seen, [])

        tab.answers({ question in
            guard case .publish(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertEqual(view.content, .data(type: "text/plain", name: "a.txt"))
            XCTAssertEqual(view.size, 5)
            return .approved(["alwaysAllow": true])
        })
        var published = try await result("publishData", hello)
        XCTAssertEqual(published["reference"], .string(ScriptedSwarm.reference))
        XCTAssertEqual(node.seen, ["GET /stamps", "POST /bzz?name=a.txt"])
        try await eventually("it is written down") { phone.swarmSites.all.first?.has(.publish) == true }

        // Large, and without a question. It goes beside the request, and
        // the node gets it piece by piece.
        let large = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 11) })
        let taken = Shared(Data())
        node.answers { exchange in
            guard exchange.method == "POST" else { return try await ScriptedSwarm.node(exchange) }
            let body = try await exchange.body()
            taken.now = body
            try await exchange.answer(201, ["Content-Type": "application/json"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#)
        }
        tab.answersNothing()
        published = try await result(
            "publishData", .init(["data": bytes(large, part: 0), "contentType": .init("image/png")]), parts: [large]
        )
        XCTAssertEqual(published["reference"], .string(ScriptedSwarm.reference))
        XCTAssertEqual(taken.now, large)

        // Taken back, it is asked again.
        try await phone.swarmSites.stop(.publish, of: site)
        tab.answers(no)
        answer = try await ask("publishData", hello)
        XCTAssertEqual(answer, .error(4001, "User rejected publish", reason: nil))
    }

    func testFilesArePublishedTogether() async throws {
        try await connect()
        let page = Data("<html>".utf8), image = Data(count: 100_000)
        let taken = Shared(Data())
        node.answers { exchange in
            guard exchange.method == "POST" else { return try await ScriptedSwarm.node(exchange) }
            let body = try await exchange.body()
            taken.now = body
            try await exchange.answer(201, ["Content-Type": "application/json"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#)
        }
        tab.answers({ question in
            guard case .publish(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertEqual(view.content, .files(2, paths: ["index.html", "a/b.png"]))
            XCTAssertEqual(view.size, 100_006)
            return .approved(["alwaysAllow": false])
        })
        let files = TypedValue(json: ["array": .array([
            TypedValue(["path": .init("index.html"), "bytes": bytes(page)]).json,
            TypedValue(["path": .init("a/b.png"), "bytes": bytes(image, part: 0)]).json,
        ])])
        let published = try await result(
            "publishFiles", .init(["files": files, "indexDocument": .init("index.html")]), parts: [image]
        )
        XCTAssertEqual(published["reference"], .string(ScriptedSwarm.reference))
        XCTAssertGreaterThan(taken.now.count, 100_006)
        XCTAssertNotNil(taken.now.range(of: Data("a/b.png".utf8)))
    }

    /// The user is taken to where it is set up, unless the page is gone.
    func testPublishingThatIsntSetUp() async throws {
        try await connect()
        phone.world.whyNotPublishing = "no-usable-stamps"
        tab.answers(yes)
        let answer = try await ask("publishData", .init(["data": text("x"), "contentType": .init("text/plain")]))
        guard case .error(4900, _, "no-usable-stamps") = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(phone.world.setUps, ["no-usable-stamps"])
        _ = try await ask("getUploadStatus", .init(["tagUid": .init(7)]))
        XCTAssertEqual(phone.world.setUps.count, 1)
    }

    /// Made up by a page that goes around the script: the engine would end
    /// over it.
    func testPartsThatDontFitAreRefused() async throws {
        try await connect()
        let data = Data(count: 70_000)
        let one = TypedValue(["data": bytes(data, part: 0), "contentType": .init("a/b")])
        for params in [
            .init(["data": bytes(data, part: 1), "contentType": .init("a/b")]),
            .init(["data": bytes(data, part: 0), "name": bytes(data, part: 0)]),
            .init(["data": TypedValue(json: ["part": 0, "bytes": "x"])]),
            .init(["data": TypedValue(json: ["part": -1, "bytes": 70000])]),
            .init(["data": TypedValue(json: ["part": 0, "bytes": -1])]),
            .init(["data": TypedValue(json: ["part": 0, "bytes": 60_000_000])]),
            .init(["a": TypedValue(json: ["part": 0, "bytes": 30_000_000]), "b": TypedValue(json: ["part": 1, "bytes": 30_000_000])]),
        ] as [TypedValue] {
            let answer = try await ask("publishData", params, parts: [data])
            XCTAssertEqual(answer, .error(-32602, "Invalid parameters", reason: nil), "\(params)")
        }
        // It has fewer than it said.
        tab.answers(yes)
        let short = try await ask("publishData", one, parts: [Data(count: 69_999)])
        guard case .error = short else { return XCTFail("\(short)") }
        XCTAssertFalse(node.seen.contains { $0.hasPrefix("POST") && phone.publisher.history.contains { $0.status == .completed } })
        // It still runs, and what isn't bytes where bytes go is the
        // engine's to refuse.
        tab.answers(no)
        let answer = try await ask("publishData", .init(["data": .init(5), "contentType": .init("a/b")]))
        guard case .error(4001, _, _) = answer else { return XCTFail("\(answer)") }
        _ = try await result("requestAccess")
    }

    // MARK: - Feeds

    func testASiteGetsAnIdentityToWriteFeeds() async throws {
        try await connect()
        let feed = TypedValue(["name": .init("posts")])
        var first: String?
        tab.answers({ question in
            guard case .feed(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertEqual(view.use, .feed("posts"))
            XCTAssertEqual(view.active, view.new.id)
            XCTAssertNotNil(view.new.owner)
            first = view.new.owner
            return .approved(["identity": .string(view.new.id), "alwaysAllow": false])
        })
        let created = try await result("createFeed", feed)
        XCTAssertEqual(created["owner"]?.string?.lowercased(), first?.lowercased())
        XCTAssertEqual(created["manifestReference"], .string(ScriptedSwarm.reference))
        let known = try await phone.swarmStores.identities(of: site)
        XCTAssertEqual(known.identities.filter { !$0.isOfNode }.map(\.owner), [first])

        // It signs with the same, and by itself once the user says so.
        for isAsked in [true, false] {
            tab.answersNothing()
            if isAsked {
                tab.answers({ question in
                    guard case .feed(let view) = question else { return .rejected }
                    XCTAssertEqual(view.use, .signingIdentity)
                    XCTAssertEqual(view.active, known.activeIdentityId)
                    return .approved(["identity": .string(view.active), "alwaysAllow": true])
                })
            }
            let identity = try await result("getSigningIdentity")
            XCTAssertEqual(identity["owner"]?.string?.lowercased(), first?.lowercased())
        }

        // The wallet is closed, so it asks for that, and for nothing else.
        await phone.wallet.lock()
        tab.asked = { [wallet = phone.wallet] prompt in
            guard case .unlock = prompt.kind else { return XCTFail("\(prompt.kind)") }
            Task {
                try await wallet.unlock()
                prompt.decide(.approved([:]))
            }
        }
        _ = try await result("getSigningIdentity")

        // Another identity is the user's to choose, and the node's own.
        tab.answers({ question in
            guard case .feed(let view) = question else { return .rejected }
            XCTAssertEqual(view.identities.count, 2)
            XCTAssertNotEqual(view.new.owner, first)
            return .approved(["identity": "bee-wallet", "alwaysAllow": false])
        })
        let second = try await result("createFeed", .init(["name": .init("other")]))
        XCTAssertEqual(second["owner"]?.string?.lowercased(), ScriptedSwarm.owner.lowercased())
        tab.answers(no)
        let answer = try await update("posts")
        XCTAssertEqual(answer, .error(4001, "User rejected feed access", reason: nil))
    }

    private func update(_ feed: String) async throws -> Answer {
        try await ask("updateFeed", .init(["feedId": .init(feed), "reference": .init(ScriptedSwarm.reference)]))
    }

    private func updated(_ feed: String, line: UInt = #line) async throws {
        let answer = try await update(feed)
        guard case .result = answer else { return XCTFail("\(feed): \(answer)", line: line) }
    }

    /// The user is asked about a feed: whose it is and who is active, and what
    /// they say.
    private func says(always: Bool, _ look: @escaping (FeedView) -> Void) {
        tab.answers({ question in
            guard case .feed(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            look(view)
            return .approved(["identity": .string(view.active), "alwaysAllow": .bool(always)])
        })
    }

    /// Made for one key, it is for no other, whichever the site has by then.
    func testARuleIsForTheKeyItWasMadeFor() async throws {
        try await connect()
        var first: SwarmIdentity?
        says(always: true) { first = $0.new }
        _ = try await result("createFeed", .init(["name": .init("posts")]))
        var kept = try await phone.swarmSites.site(site)
        XCTAssertEqual(kept?.isCovered(by: .feeds), true)
        // It answers for more feeds, and for this one.
        tab.answersNothing()
        _ = try await result("createFeed", .init(["name": .init("notes")]))
        try await updated("posts")

        // The site changes to the node's key.
        let node = try await phone.swarmStores.identities(of: site).identities.first(where: \.isOfNode)
        try await phone.swarmStores.letWriteFeeds(site, as: XCTUnwrap(node), isNew: false)
        kept = try await phone.swarmSites.site(site)
        XCTAssertEqual(kept?.isCovered(by: .feeds), false)
        XCTAssertEqual(kept?.isForAnotherKey(.feeds), true)
        // A feed goes on with its own, which the user is shown, and nothing
        // else to pick. The site keeps the one it has.
        var asked = 0
        says(always: false) { view in
            asked += 1
            XCTAssertEqual(view.choices, [first])
            XCTAssertEqual(view.publisher, first)
            XCTAssertTrue(view.publisher.map(view.isNewToSite) == true)
        }
        try await updated("posts")
        XCTAssertEqual(asked, 1)
        var active = try await phone.swarmStores.identities(of: site).activeIdentityId
        XCTAssertEqual(active, node?.id)
        says(always: false) { XCTAssertNil($0.publisher); XCTAssertEqual($0.active, node?.id) }
        _ = try await result("createFeed", .init(["name": .init("of the node")]))

        // A rule for the feed's key makes it the site's, and isn't for the
        // node's feed: the engine finds that out, and the user is asked.
        says(always: true) { XCTAssertEqual($0.publisher, first) }
        try await updated("posts")
        active = try await phone.swarmStores.identities(of: site).activeIdentityId
        XCTAssertEqual(active, first?.id)
        kept = try await phone.swarmSites.site(site)
        XCTAssertEqual(kept?.isCovered(by: .feeds), true)
        asked = 0
        says(always: false) { asked += 1; XCTAssertEqual($0.publisher, node) }
        try await updated("of the node")
        XCTAssertEqual(asked, 1)
    }

    /// Nobody can agree to what isn't there. The engine says so.
    func testNobodyIsAskedAboutAFeedThatIsNone() async throws {
        try await connect()
        says(always: false) { _ in }
        _ = try await result("createFeed", .init(["name": .init("posts")]))
        tab.answersNothing()
        guard case .error(let code, _, let reason) = try await update("others") else { return XCTFail("written") }
        XCTAssertEqual([code, 0], [-32602, 0])
        XCTAssertEqual(reason, "feed_not_found")
    }

    func testNobodyIsAskedAboutKeysThatAreNone() async throws {
        try await connect()
        var answer = try await ask("deriveSharedSecrets", .init(["publicKeys": .init(json: ["array": [["string": "0x02"]]])]))
        guard case .error(-32602, _, _) = answer else { return XCTFail("\(answer)") }
        let key = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        tab.answers({ question in
            guard case .feed(let view) = question else { return .rejected }
            XCTAssertEqual(view.use, .sharedSecrets(with: ["0x" + key]))
            return .rejected
        })
        answer = try await ask("deriveSharedSecrets", .init(["publicKeys": .init(json: ["array": [["string": .string(key)]]])]))
        XCTAssertEqual(answer, .error(4001, "User rejected feed access", reason: nil))
    }

    // MARK: - Messages

    private let topic = "chat"

    func testMessagesComeAndGo() async throws {
        try await connect()
        var answer = try await ask("subscribe", .init(["kind": .init("pss"), "topic": .init(topic), "history": .init(1)]))
        XCTAssertEqual(answer, .error(-32602, "history must be a boolean", reason: "invalid_params"))

        tab.answers({ question in
            guard case .messaging(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertEqual(view, MessagingView(.subscribe, .init(["topic": .init("chat")]), isGrant: true))
            return .approved([:])
        })
        let subscribed = try await result("subscribe", .init(["kind": .init("pss"), "topic": .init(topic)]))
        let id = try XCTUnwrap(subscribed["subscriptionId"]?.string)
        let socket = try XCTUnwrap(phone.world.sockets.values.first)
        socket.push(Data("hi".utf8))
        guard case .swarm("message", let message)? = tab.heard.last else { return XCTFail("\(tab.heard)") }
        XCTAssertEqual(message["subscription"], .string(id))
        XCTAssertEqual(message["result"]?["data"], .string(Data("hi".utf8).base64EncodedString()))

        // Each message is the user's, until they say otherwise.
        let key = ScriptedSwarm.publicKey
        let send = TypedValue([
            "recipient": .init(key), "topic": .init(topic), "targets": .init("0a0a"), "data": text("hello"),
        ])
        tab.answers(no)
        answer = try await ask("sendPss", send)
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        tab.answers({ question in
            guard case .messaging(let view) = question else { return .rejected }
            XCTAssertFalse(view.isGrant)
            XCTAssertEqual(view.size, 5)
            return .approved(["alwaysAllow": true])
        })
        for _ in 0..<2 { _ = try await result("sendPss", send) }
        XCTAssertEqual(node.seen.filter { $0.hasPrefix("POST /pss/send/") }.count, 2)

        // Another page can't end it, and isn't told so.
        let other = Tab("https://other.example", 9)
        var left = try await result("unsubscribe", .init(["subscriptionId": .init(id)]), from: other)
        XCTAssertEqual(left, ["unsubscribed": true])
        XCTAssertFalse(socket.cancelled)
        left = try await result("unsubscribe", .init(["subscriptionId": .init(id)]))
        XCTAssertEqual(left, ["unsubscribed": true])
        XCTAssertTrue(socket.cancelled)
        answer = try await ask("unsubscribe")
        XCTAssertEqual(answer, .error(-32602, "subscriptionId is required", reason: "invalid_params"))
    }

    func testASubscriptionEndsWithItsPageOrThePermission() async throws {
        try await connect()
        let ask = TypedValue(["kind": .init("pss"), "topic": .init(topic)])
        tab.answers(yes)
        _ = try await result("subscribe", ask)
        let first = try XCTUnwrap(phone.world.sockets.values.first)
        tab.load("https://app.example/other", 2)
        phone.swarm.left(1)
        XCTAssertTrue(first.cancelled)
        first.push(Data("late".utf8))
        XCTAssertEqual(tab.heard, [])

        tab.answersNothing()
        _ = try await result("subscribe", ask)
        let second = try XCTUnwrap(phone.world.sockets.values.first)
        XCTAssertFalse(second.cancelled)
        try await phone.swarmSites.stopMessages(site)
        XCTAssertTrue(second.cancelled)
        XCTAssertEqual(tab.heard, [], "it is still connected")
    }

    // MARK: - Shares

    func testAShareIsOpenedForWhomTheUserSays() async throws {
        try await connect()
        let publisher = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let history = String(repeating: "d3", count: 32)
        let share = TypedValue([
            "reference": .init(ScriptedSwarm.reference), "publisher": .init(publisher), "historyAddress": .init(history),
        ])
        node.answers { exchange in
            guard exchange.path == "/bytes/\(ScriptedSwarm.reference)" else { return try await ScriptedSwarm.node(exchange) }
            XCTAssertEqual(exchange.headers["swarm-act-publisher"], publisher)
            try await exchange.answer(200, ["Content-Type": "application/octet-stream"], "secret")
        }
        var answer = try await ask("openAct", .init(["reference": .init("x")]))
        guard case .error(-32602, _, _) = answer else { return XCTFail("\(answer)") }
        tab.answers({ question in
            guard case .share(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertEqual(view.address, "0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf")
            XCTAssertEqual(view.reference, ScriptedSwarm.reference)
            return .approved(["alwaysAllow": true])
        })
        // Both at once: the first answer is the other's too.
        async let one = ask("openAct", share)
        async let two = ask("openAct", share)
        for opened in try await [one, two] {
            guard case .result = opened else { XCTFail("\(opened)"); continue }
        }
        try await eventually("it is written down") { phone.swarmSites.all.first?.publishers == [publisher] }
        try await phone.swarmSites.forget(publisher, of: site)
        tab.answers(no)
        answer = try await ask("openAct", share)
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
    }

    // MARK: - Storage

    func testASiteSignsTheNodeIn() async throws {
        try await connect()
        tab.answers({ question in
            XCTAssertEqual(question, .storage(.access))
            return .approved([:])
        })
        let owner = try await result("getStorageOwner")
        XCTAssertEqual(owner["owner"], .string(ScriptedSwarm.owner))

        let nonce = TypedValue(["nonce": .init("abcdefgh12345678")])
        tab.answers({ question in
            XCTAssertEqual(question, .storage(.signIn))
            return .approved(["alwaysAllow": true])
        })
        let signedIn = try await result("signIn", nonce)
        XCTAssertEqual(signedIn["address"], .string(ScriptedSwarm.owner))
        tab.answersNothing()
        _ = try await result("signIn", nonce)

        // Closed, the wallet can't say whose the node is.
        await phone.wallet.lock()
        tab.asked = { prompt in
            guard case .unlock = prompt.kind else { return XCTFail("\(prompt.kind)") }
            prompt.decide(.rejected)
        }
        let answer = try await ask("getStorageOwner")
        XCTAssertEqual(answer, .error(4001, "User cancelled unlock", reason: nil))
    }

    // MARK: - Manifests

    private static let reference = String(repeating: "e5", count: 32)

    private func manifest(_ capabilities: String) -> String {
        """
        {"schema":"swarm-manifest/1","name":"Notes","description":"Keeps notes","capabilities":{"swarm":{\(capabilities)}}}
        """
    }

    /// The user decides on all of it at once, before anything is done.
    func testAManifestAsksForAllThereIs() async throws {
        let notes = Tab("bzz://\(Self.reference)/", 1)
        let file = "bzz://\(Self.reference)/swarm-manifest.json"
        phone.world.manifests.now[file] = manifest(
            #""publish":{"why":"Save notes"},"feeds":{"why":"Keep a list of notes"}"#
        )
        notes.answers({ question in
            guard case .manifest(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertEqual(view.name, "Notes")
            XCTAssertEqual(view.changed.map(\.why), ["Save notes", "Keep a list of notes"])
            XCTAssertEqual(view.removed, [])
            XCTAssertTrue(view.createsIdentity)
            XCTAssertFalse(view.isUpdate)
            return .approved(["outcome": "allow"])
        })
        _ = try await result("requestAccess", from: notes)
        XCTAssertEqual(phone.world.manifestsRead.now, [file])
        try await eventually("the page hears it") { notes.heard.map { $0 }.count == 1 }
        // What the manifest asked for needs no more questions.
        notes.answersNothing()
        _ = try await result("publishData", .init(["data": text("x"), "contentType": .init("text/plain")]), from: notes)

        // One that wants more asks again, in the next document only.
        phone.world.manifests.now[file] = manifest(
            #""publish":{"why":"Save notes"},"feeds":{"why":"Keep a list of notes"},"messaging":{"why":"Share notes"}"#
        )
        _ = try await result("requestAccess", from: notes)
        XCTAssertEqual(phone.world.manifestsRead.now.count, 1)
        notes.load("bzz://\(Self.reference)/other", 2)
        phone.swarm.left(1)
        notes.answers({ question in
            guard case .manifest(let view) = question else { XCTFail("\(String(describing: question))"); return .rejected }
            XCTAssertTrue(view.isUpdate)
            XCTAssertEqual(view.changed.map(\.why), ["Share notes"])
            return .rejected
        })
        // A "no" stands for the document, whatever it asks next.
        for method in ["requestAccess", "getMessagingIdentity"] {
            let answer = try await ask(method, from: notes)
            XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil), method)
        }
    }

    /// What the user agreed to in it, and how they take that back.
    func testWhatASitesManifestHas() async throws {
        let key = "bzz://\(Self.reference)", notes = Tab("bzz://\(Self.reference)/", 1)
        phone.world.manifests.now["\(key)/swarm-manifest.json"] = manifest(
            #""publish":{"why":"Save notes"},"feeds":{"why":"Keep a list of notes"}"#
        )
        var kept = try await phone.swarmSites.manifest(of: key)
        XCTAssertNil(kept)
        notes.answers({ _ in .approved(["outcome": "allow"]) })
        _ = try await result("requestAccess", from: notes)
        kept = try await phone.swarmSites.manifest(of: key)
        XCTAssertEqual(kept?.app?.name, "Notes")
        XCTAssertEqual(kept?.capabilities.map(\.name), ["feeds", "publish"])
        XCTAssertEqual(kept?.capabilities.map(\.decision), [.managed, .managed])
        XCTAssertEqual(kept?.last?.decision, .managed)
        XCTAssertLessThan(abs(kept?.last?.at.timeIntervalSinceNow ?? 1000), 60)

        try await phone.swarmSites.askEachTime(for: "publish", of: key)
        kept = try await phone.swarmSites.manifest(of: key)
        XCTAssertEqual(kept?.capabilities.map(\.decision), [.managed, .individual])
        notes.answers(no)
        let answer = try await ask("publishData", .init(["data": text("x"), "contentType": .init("text/plain")]), from: notes)
        XCTAssertEqual(answer, .error(4001, "User rejected publish", reason: nil))
    }

    /// Two requests at once are one question, and both wait for it.
    func testAManifestIsReadOnce() async throws {
        let notes = Tab("bzz://\(Self.reference)/", 1)
        phone.world.manifests.now["bzz://\(Self.reference)/swarm-manifest.json"] = manifest(#""publish":{"why":"Save notes"}"#)
        notes.answers({ _ in .approved(["outcome": "individual"]) })
        async let one = result("requestAccess", from: notes)
        async let two = result("requestAccess", from: notes)
        for access in try await [one, two] { XCTAssertEqual(access["connected"], true) }
        XCTAssertEqual(phone.world.manifestsRead.now.count, 1)

        // The user would rather be asked for each thing by itself.
        notes.answers(no)
        let answer = try await ask("publishData", .init(["data": text("x"), "contentType": .init("text/plain")]), from: notes)
        XCTAssertEqual(answer, .error(4001, "User rejected publish", reason: nil))
    }

    // MARK: - Pages that go

    func testAnAnswerForAPageThatIsGoneIsNobodys() async throws {
        try await connect()
        var prompt: CorePrompt?
        tab.asked = { prompt = $0 }
        var answers = 0
        phone.swarm.request(
            "swarm_publishData", .init(["data": text("x"), "contentType": .init("text/plain")]), from: tab
        ) { _, _, _ in throw NeverCame() } answer: { _ in answers += 1 }
        try await eventually("the user is asked") { prompt != nil }
        tab.load("https://other.example", 2)
        phone.swarm.left(1)
        prompt?.decide(.approved(["alwaysAllow": true]))
        try await eventually("the question is over") { tab.prompt == nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(node.seen, [])
        XCTAssertEqual(phone.swarmSites.all.first?.has(.publish), false)
    }

    /// Two at once are asked one after the other.
    func testQuestionsWaitForEachOther() async throws {
        try await connect()
        var asked: [CorePrompt] = []
        tab.asked = { asked.append($0) }
        let hello = TypedValue(["data": text("x"), "contentType": .init("text/plain")])
        async let one = ask("publishData", hello)
        async let two = ask("publishData", hello)
        try await eventually("the first question") { asked.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(asked.count, 1)
        asked[0].decide(.rejected)
        try await eventually("the second question") { asked.count == 2 }
        asked[1].decide(.approved(["alwaysAllow": false]))
        let answers = try await [one, two]
        XCTAssertEqual(answers.filter { if case .result = $0 { true } else { false } }.count, 1)
    }
}
