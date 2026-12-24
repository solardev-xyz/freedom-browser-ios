import CoreKit
@testable import Freedom
import XCTest

/// Real pages in a web view, and what their providers let them do.
@MainActor
final class PageBridgeTests: XCTestCase {
    private var phone: ScriptedPhone!
    private var site: ScriptedSwarm!
    private var tab: WebTab!
    private let served = Shared<[String: (headers: [String: String], body: String)]>([:])

    private static let page = (headers: ["Content-Type": "text/html"], body: "<!DOCTYPE html><title>A page</title>")

    override func setUp() async throws {
        phone = try await ScriptedPhone()
        site = try await Self.server(served)
        tab = WebTab(phone)
    }

    override func tearDown() async throws {
        tab.bridge.left()
        site.stop()
        await phone.end()
        (phone, site, tab) = (nil, nil, nil)
    }

    private static func server(_ served: Shared<[String: (headers: [String: String], body: String)]>) async throws -> ScriptedSwarm {
        let site = try await ScriptedSwarm()
        site.answers { exchange in
            let page = served.now[exchange.path] ?? page
            try await exchange.answer(200, page.headers, page.body)
        }
        return site
    }

    private var origin: String { String(site.address.absoluteString) }

    private func eventually(_ note: String, line: UInt = #line, _ isSo: () async throws -> Bool) async throws {
        for _ in 0..<200 {
            if try await isSo() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(note, line: line)
    }

    // MARK: - The wallet

    func testAPageFindsTheWallet() async throws {
        served.now["/"] = (["Content-Type": "text/html"], """
        <!DOCTYPE html><script>
        heard = []; found = [];
        window.addEventListener('eip6963:announceProvider', (event) => found.push(event.detail));
        window.dispatchEvent(new Event('eip6963:requestProvider'));
        for (const name of ['connect', 'accountsChanged', 'chainChanged']) ethereum.on(name, (data) => heard.push([name, data]));
        </script>
        """)
        try await tab.load(site.address)
        let info = try await tab.run("return { ...found[0].info, same: found[0].provider === ethereum, icon: found[0].info.icon.length > 1000 }")
        XCTAssertEqual(info["name"], "Freedom Browser")
        XCTAssertEqual(info["rdns"], "baby.freedom.browser")
        XCTAssertEqual(info["same"], true)
        XCTAssertEqual(info["icon"], true)
        XCTAssertNotNil(info["uuid"]?.string.flatMap(UUID.init(uuidString:)))

        // Before it is connected.
        var chain = try await tab.run("return await ethereum.request({ method: 'eth_chainId' })")
        XCTAssertEqual(chain, "0x64")
        let none = try await tab.run("return await ethereum.send('eth_accounts')")
        XCTAssertEqual(none, [])
        tab.asked = { $0.decide(.rejected) }
        let refused = try await tab.error(of: "ethereum.enable()")
        XCTAssertEqual(refused?.code, 4001)

        tab.asked = { prompt in
            XCTAssertEqual(prompt.site.key, self.origin)
            prompt.decide(.approved(["walletIndex": 0]))
        }
        let accounts = try await tab.run("return await ethereum.request({ method: 'eth_requestAccounts' })")
        XCTAssertEqual(accounts, [.string(TestPhrase.address)])
        try await eventually("it hears of it") {
            try await tab.run("return heard.length") == 2
        }
        let heard = try await tab.run("return heard")
        XCTAssertEqual(heard, [["accountsChanged", [.string(TestPhrase.address)]], ["connect", ["chainId": "0x64"]]])
        let state = try await tab.run("return [ethereum.selectedAddress, ethereum.chainId, ethereum.networkVersion, ethereum.isConnected()]")
        XCTAssertEqual(state, [.string(TestPhrase.address), "0x64", "100", true])

        // The site's next page hears of no change, and is told in answers.
        try await tab.load(site.address.appending(path: "next"))
        let next = try await tab.run("""
        const before = ethereum.isConnected();
        await ethereum.enable();
        await ethereum.request({ method: 'eth_chainId' });
        return [before, ethereum.selectedAddress, ethereum.chainId, ethereum.isConnected()];
        """)
        XCTAssertEqual(next, [false, .string(TestPhrase.address), "0x64", true])

        // The user picks another network, and the page hears that too.
        phone.pages.networkChanged(to: 1)
        try await eventually("it hears of it") {
            try await tab.run("return ethereum.chainId") == "0x1"
        }
        chain = try await tab.run("return await new Promise((done) => ethereum.sendAsync({ id: 7, method: 'eth_chainId' }, (_, answer) => done(answer)))")
        XCTAssertEqual(chain["id"], 7)
        XCTAssertEqual(chain["result"], "0x64")
    }

    func testAMessageIsSignedAsThePageSentIt() async throws {
        try await tab.load(site.address)
        tab.asked = { $0.decide(.approved(["walletIndex": 0])) }
        try await tab.run("await ethereum.enable()")
        var seen: SignView?
        tab.asked = { prompt in
            if case .sign(let view) = prompt.kind { seen = view }
            prompt.decide(.approved(["alwaysAllow": false]))
        }
        let signature = try await tab.run("""
        const text = 'Grüße "\\\\" \\u2028 </script>';
        const hex = '0x' + [...new TextEncoder().encode(text)].map((byte) => byte.toString(16).padStart(2, '0')).join('');
        return await ethereum.request({ method: 'personal_sign', params: [hex, '\(TestPhrase.address)'] })
        """)
        XCTAssertEqual(signature.string?.count, 132)
        XCTAssertNotNil(seen)
        for bad in ["[new Uint8Array([1, 2])]", "[1n]", "[{ a: new ArrayBuffer(1) }]"] {
            let error = try await tab.error(of: "ethereum.request({ method: 'personal_sign', params: \(bad) })")
            XCTAssertEqual(error, .init(code: -32602, message: "Invalid parameters"), bad)
        }
    }

    func testAnUnencryptedPageHasNoWallet() {
        for (address, may) in [
            ("https://a.example", true), ("http://a.example", false), ("ipfs://bafybeigdyr", true), ("rad://z3gqcJUoA1n9HaHKufZs5FCSGazv5", true),
            ("bzz://name.eth/x", true), ("about:blank", true),
        ] {
            let site = PageDocument(navigation: 1, at: URL(string: address)).site
            XCTAssertEqual(PageBridge.mayUseWallet(site), may, address)
        }
    }

    // MARK: - Swarm

    private func connect() async throws {
        tab.asked = { $0.decide(.approved([:])) }
        try await tab.run("await swarm.requestAccess()")
        tab.asked = { XCTFail("nothing to ask: \($0.kind)") }
    }

    func testBytesComeThroughWhole() async throws {
        let taken = Shared(Data())
        phone.gateway.answers { exchange in
            guard exchange.method == "POST" else { return try await ScriptedSwarm.node(exchange) }
            let body = try await exchange.body()
            taken.now = body
            try await exchange.answer(201, ["Content-Type": "application/json"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#)
        }
        try await tab.load(site.address)
        try await connect()
        tab.asked = { $0.decide(.approved(["alwaysAllow": true])) }
        let answer = try await tab.run("""
        const data = new Uint8Array(3_000_000).map((_, i) => i * 11);
        const { reference } = await swarm.publishData({ data, contentType: 'image/png' });
        return [reference, data.length];
        """)
        XCTAssertEqual(answer, [.string(ScriptedSwarm.reference), 3_000_000])
        XCTAssertEqual(taken.now, Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 11) }))

        // Text, a buffer and many files, inline and beside the message.
        _ = try await tab.run("""
        await swarm.publishData({ data: 'Grüße', contentType: 'text/plain' });
        await swarm.publishData({ data: new Uint8Array([1, 2, 3]).buffer, contentType: 'a/b' });
        await swarm.publishFiles({ files: [
          { path: 'index.html', bytes: new TextEncoder().encode('<html>'), contentType: 'text/html' },
          ...[70000, 30000, 200000].map((length, i) => ({ path: `${i}.bin`, bytes: new Uint8Array(length).fill(i + 65) })),
        ], indexDocument: 'index.html' });
        """)
        for (i, length) in [70_000, 30_000, 200_000].enumerated() {
            XCTAssertNotNil(taken.now.range(of: Data(repeating: UInt8(i + 65), count: length)))
        }
    }

    func testBytesAreRead() async throws {
        let swarm = MemorySwarm()
        swarm.use(for: phone.gateway)
        let reference = try swarm.keep(Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 11) }))
        try await tab.load(site.address)
        try await connect()
        let read = try await tab.run("""
        const { data, encoding } = await swarm.readData({ reference: '\(reference)' });
        const bytes = Uint8Array.from(atob(data), (c) => c.charCodeAt(0));
        return [encoding, bytes.length, bytes.every((byte, i) => byte === (i * 11) % 256)];
        """)
        XCTAssertEqual(read, ["base64", 700_000, true])
    }

    func testWhatCannotBeSent() async throws {
        try await tab.load(site.address)
        try await connect()
        for (expression, code, message, reason) in [
            ("swarm.publishData({ data: new Uint8Array(10485760 + 65537), contentType: 'a/b' })", -32602,
             "Payload exceeds maximum size of 10485760 bytes", "payload_too_large"),
            ("swarm.publishData({ data: () => 1 })", -32602, "Invalid parameters", nil),
            ("swarm.readChunk({ reference: 'x'.repeat(1100000) })", -32005, "Limit exceeded", nil),
            ("swarm.readChunk({ a: new Array(10001).fill(0) })", -32005, "Limit exceeded", nil),
            ("swarm.readChunk(Array(40).fill(0).reduce((inner) => ({ inner }), {}))", -32005, "Limit exceeded", nil),
            ("swarm.request({})", -32602, "method is required", "invalid_params"),
            ("swarm.request({ method: 'swarm_nothing' })", 4200, "Unknown method: swarm_nothing", nil),
        ] as [(String, Int, String, String?)] {
            let error = try await tab.error(of: expression)
            XCTAssertEqual(error, .init(code: code, message: message, reason: reason), expression)
        }
        // As deep and as many as it may be.
        for params in ["Array(31).fill(0).reduce((inner) => ({ inner }), {})", "{ a: new Array(9000).fill(0) }"] {
            let error = try await tab.error(of: "swarm.readChunk(\(params))")
            XCTAssertEqual(error?.code, -32602, "\(params): \(error?.message ?? "")")
        }
    }

    /// A page can speak to the app past its script. The engine runs for all
    /// of them, and goes on.
    func testAForgedMessageDoesNoHarm() async throws {
        try await tab.load(site.address)
        try await connect()
        let deep = #"'[{"array":'.repeat(2000) + ']'.repeat(10)"#
        for message in [
            #"{ id: 1, method: 'swarm_publishData', params: '{"object":[["data",{"bytes":70000,"kind":"Uint8Array","part":1}]]}' }"#,
            #"{ id: 4, method: 'swarm_readChunk', params: '{"what":1}' }"#,
            "{ id: 5, method: 'swarm_readChunk', params: \(deep) }",
            #"{ id: 6, method: 'swarm_readChunk', params: '{"object":[["reference"]]}' }"#,
            "{ id: 7, method: 'swarm_readChunk', params: 7 }", "{ id: 0, method: 'swarm_readChunk', params: '{}' }",
            "{ id: 'a' }", "null", "[1]", "'text'", "{ id: 8, method: {}, params: '{}' }",
        ] {
            try await tab.run("webkit.messageHandlers.freedomSwarm.postMessage(\(message))")
        }
        for params in [#"'['.repeat(20000)"#, "'{'", #"'['.repeat(99) + ']'.repeat(99)"#, "'7'"] {
            try await tab.run("webkit.messageHandlers.freedomEthereum.postMessage({ id: 9, method: 'personal_sign', params: \(params) })")
        }
        try await Task.sleep(for: .milliseconds(300))
        let access = try await tab.run("return await swarm.requestAccess()")
        XCTAssertEqual(access["connected"], true)
        XCTAssertEqual(phone.gateway.seen, [])
    }

    /// The app takes them piece by piece, and none before the user has said
    /// yes: a page could ask for any number of uploads.
    func testBytesStayWithThePageUntilTheyAreWanted() async throws {
        let taken = Shared<[Data]>([])
        phone.gateway.answers { exchange in
            guard exchange.method == "POST" else { return try await ScriptedSwarm.node(exchange) }
            taken.now.append(try await exchange.body())
            try await exchange.answer(201, ["Content-Type": "application/json"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#)
        }
        try await tab.load(site.address)
        try await connect()
        var prompts: [CorePrompt] = []
        tab.asked = { prompts.append($0) }
        try await tab.run("""
        window.pieces = [];
        const { piece } = __freedomSwarm;
        __freedomSwarm.piece = (...asked) => { pieces.push(asked[3]); return piece(...asked) };
        window.uploads = Promise.allSettled([1, 2, 3].map((i) => swarm.publishData({ data: new Uint8Array(2_000_000).fill(i), contentType: 'a/b' })));
        """)
        for number in 1...3 {
            try await eventually("asked \(number) times") { prompts.count == number }
            try await Task.sleep(for: .milliseconds(100))
            guard case .array(let pieces) = try await tab.run("return pieces") else { return XCTFail("no pieces") }
            XCTAssertEqual(pieces.isEmpty, number == 1, "\(pieces)")
            for case .number(let size) in pieces { XCTAssertLessThanOrEqual(size, 262_144) }
            prompts[number - 1].decide(.approved(["alwaysAllow": false]))
            try await eventually("upload \(number)") { taken.now.count == number }
            XCTAssertTrue(taken.now.last == Data(repeating: UInt8(number), count: 2_000_000), "another's bytes")
        }
        let outcomes = try await tab.run("return (await uploads).map(({ status }) => status)")
        XCTAssertEqual(outcomes, ["fulfilled", "fulfilled", "fulfilled"])
    }

    /// Of a page that goes around its script.
    func testBytesThatAreNotThere() async throws {
        let taken = Shared(0)
        phone.gateway.answers { exchange in
            guard exchange.method == "POST" else { return try await ScriptedSwarm.node(exchange) }
            taken.now += try await exchange.body().count
            try await exchange.answer(201, ["Content-Type": "application/json"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#)
        }
        try await tab.load(site.address)
        try await connect()
        tab.asked = { $0.decide(.approved(["alwaysAllow": false])) }
        for piece in ["() => null", "() => 'AQI='", "() => ({})", "() => { throw 1 }", "() => 'A'.repeat(1e6)"] {
            let error = try await tab.error(of: """
            (async () => {
              __freedomSwarm.piece = \(piece);
              await swarm.publishData({ data: new Uint8Array(300_000), contentType: 'a/b' });
            })()
            """)
            XCTAssertNotNil(error, piece)
        }
        XCTAssertEqual(taken.now, 0)
        // More at once than anyone needs. The page's last ones are refused.
        tab.asked = { _ in }
        let refused = try await tab.run("""
        const all = Array.from({ length: 70 }, () => swarm.publishData({ data: 'x', contentType: 'a/b' }).catch((e) => e.code));
        return await Promise.race([Promise.all(all.slice(64)), new Promise((done) => setTimeout(() => done('waits'), 10000))]);
        """)
        XCTAssertEqual(refused, .array(Array(repeating: -32005, count: 6)))
    }

    // MARK: - Radicle

    func testAPageWritesOnRadicle() async throws {
        try await tab.load(site.address)
        try await tab.run("heard = []; for (const name of ['connect', 'seedStatus']) radicle.on(name, (data) => heard.push([name, data]))")
        tab.asked = { prompt in
            if case .radicle(.write) = prompt.kind { return prompt.decide(.approved(["outcome": "once"])) }
            prompt.decide(.approved([:]))
        }
        let connected = try await tab.run("return await radicle.requestAccess()")
        XCTAssertEqual(connected["origin"], .string(origin))
        let made = try await tab.run("""
        return await radicle.createIssue({ rid: '\(ScriptedRadicle.repository)', title: 'Grüße', description: 'a "\\n" \\u2028' })
        """)
        XCTAssertEqual(made, ["id": "a1b2c3"])
        XCTAssertEqual(phone.repositories.asked, ["issue \(ScriptedRadicle.repository) Grüße|a \"\n\" \u{2028}|"])
        let error = try await tab.error(of: "radicle.request({ method: 'radicle_seed', params: { rid: 5 } })")
        XCTAssertEqual(error, .init(code: -32602, message: "Invalid Radicle repository ID", reason: "invalid_rid"))
        let loop = try await tab.error(of: "(() => { const a = {}; a.a = a; return radicle.seed(a) })()")
        XCTAssertEqual(loop, .init(code: -32602, message: "Invalid parameters"))

        try await tab.run("await radicle.getSeedStatus({ rid: '\(ScriptedRadicle.repository)' })")
        phone.radicle.fetching(["rid": ScriptedRadicle.repository, "state": "fetched", "progress": NSNull()])
        try await eventually("it hears of it") { try await tab.run("return heard.length") == 2 }
        let heard = try await tab.run("return heard")
        XCTAssertEqual(heard, [
            ["connect", ["origin": .string(origin)]],
            ["seedStatus", ["rid": .string(ScriptedRadicle.repository), "state": "fetched", "progress": .null]],
        ])
    }

    // MARK: - Whose it is

    /// It must not act as the page it is in.
    func testAFrameIsNobody() async throws {
        served.now["/frame"] = (["Content-Type": "text/html"], """
        <!DOCTYPE html><script>
        parent.has = [typeof window.ethereum, typeof window.swarm, typeof window.radicle];
        const post = (name, message) => window.webkit.messageHandlers[name].postMessage(message);
        post('freedomSwarm', { id: 1, method: 'swarm_publishData', params: '{"object":[["data",{"string_bytes":1,"base64":"eA=="}]]}' });
        post('freedomEthereum', { id: 1, method: 'eth_requestAccounts', params: '[]' });
        post('freedomRadicle', { id: 1, method: 'radicle_requestAccess', params: '{}' });
        </script>
        """)
        try await tab.load(site.address)
        try await connect()
        try await tab.run("""
        const frame = document.createElement('iframe'); frame.src = '/frame';
        await new Promise((done) => { frame.onload = done; document.body.append(frame); });
        """)
        let has = try await tab.run("return window.has")
        XCTAssertEqual(has, ["undefined", "undefined", "undefined"])
        // Nothing was asked, or the tab would have failed.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(phone.gateway.seen, [])
    }

    func testASandboxedPageIsNobody() async throws {
        served.now["/sandboxed"] = (
            ["Content-Type": "text/html", "Content-Security-Policy": "sandbox allow-scripts"], Self.page.body
        )
        try await tab.load(site.address)
        try await connect()
        try await tab.load(site.address.appending(path: "sandboxed"))
        for expression in ["swarm.requestAccess()", "swarm.getCapabilities()", "ethereum.enable()", "radicle.getCapabilities()"] {
            let error = try await tab.error(of: expression)
            XCTAssertEqual(error?.code, 4100, expression)
            XCTAssertEqual(error?.message, "This page has no address to connect from yet", expression)
        }
    }

    // MARK: - From one page to the next

    func testAPageLeavesNothingBehind() async throws {
        try await tab.load(site.address)
        try await connect()
        tab.asked = { $0.decide(.approved([:])) }
        try await tab.run("await swarm.subscribe({ kind: 'pss', topic: 'chat' })")
        let socket = try XCTUnwrap(phone.world.sockets.values.first)
        // A question is open, and stays so.
        var open: CorePrompt?
        tab.asked = { open = $0 }
        try await tab.run("swarm.publishData({ data: 'x', contentType: 'text/plain' }).catch(() => {}); return null")
        try await eventually("the user is asked") { open != nil }

        try await tab.load(site.address.appending(path: "next"))
        XCTAssertTrue(socket.cancelled)
        try await eventually("the question is gone") { tab.bridge.prompt == nil }
        open?.decide(.approved(["alwaysAllow": true]))
        // Still connected, for it is the same site.
        tab.asked = { XCTFail("nothing to ask: \($0.kind)") }
        let access = try await tab.run("return await swarm.requestAccess()")
        XCTAssertEqual(access["connected"], true)
        XCTAssertFalse(phone.gateway.seen.contains { $0.hasPrefix("POST") }, "\(phone.gateway.seen)")
        XCTAssertEqual(phone.swarmSites.all.first?.has(.publish), false)
    }

    /// WebKit keeps a page that is left, and may bring it back as it was.
    func testAPageThatComesBackDoesntWaitForever() async throws {
        try await tab.load(site.address)
        try await connect()
        var open: CorePrompt?
        tab.asked = { open = $0 }
        // The second waits until the first is answered.
        for request in ["ethereum.enable()", "swarm.publishData({ data: 'x', contentType: 'text/plain' })"] {
            try await tab.run("""
            window.ended ??= [];
            \(request).catch((error) => ended.push([error.code, error.message]));
            return null
            """)
            try await eventually("the user is asked") { open != nil }
        }
        try await tab.load(site.address.appending(path: "next"))
        try await tab.goBack()
        guard try await tab.run("return Array.isArray(window.ended)") == true else {
            throw XCTSkip("WebKit has loaded it anew")
        }
        try await eventually("both have ended") {
            try await tab.run("return ended") == [[-32603, "Request timed out"], [-32603, "Request timed out"]]
        }
        tab.asked = { XCTFail("nothing to ask: \($0.kind)") }
        let access = try await tab.run("return await swarm.requestAccess()")
        XCTAssertEqual(access["connected"], true)
    }

    /// Two documents of one site hear the same, each once.
    func testASiteHearsWithoutAsking() async throws {
        try await tab.load(site.address)
        let other = WebTab(phone)
        try await other.load(site.address)
        for tab in [tab!, other] {
            try await tab.run("window.heard = []; for (const name of ['connect', 'disconnect']) swarm.on(name, (data) => heard.push([name, data.origin]))")
        }
        try await connect()
        for tab in [tab!, other] {
            try await eventually("it hears of it") {
                try await tab.run("return heard") == [["connect", .string(origin)]]
            }
        }
        try await phone.swarmSites.disconnect(origin)
        for tab in [tab!, other] {
            try await eventually("it hears of it") {
                try await tab.run("return heard.length") == 2
            }
        }
        other.bridge.left()
    }
}
