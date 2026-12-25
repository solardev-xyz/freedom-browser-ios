@testable import Freedom
import XCTest

/// What a paired computer asks for, through the real engine. The connection
/// to it is scripted; `WebViewOpenLVEngineTests` has the real one.
@MainActor
final class PairedBrowserTests: XCTestCase {
    private final class Connection: OpenLVSessionEngine {
        var requestHandler: ((String, [Any]) async -> OpenLVResponse)?
        var statusHandler: ((OpenLVEngineStatus) -> Void)?
        private(set) var started: [String] = []
        var fails = false

        func start(uri: String) async throws {
            if fails { throw CocoaError(.fileNoSuchFile) }
            started.append(uri)
        }

        func stop() {}
    }

    private enum Answer: Equatable {
        case result(JSONValue)
        case error(Int)
    }

    private var phone: ScriptedPhone!
    private var browser: PairedBrowser!
    private let connection = Connection()

    override func setUp() async throws {
        phone = try await ScriptedPhone()
        browser = PairedBrowser(runtime: phone.runtime, pages: phone.pages) { [connection] in connection }
    }

    override func tearDown() async throws {
        browser.stop()
        browser = nil
        await phone.end()
        phone = nil
    }

    private func scan(_ code: String = "openlv://one@1?p=mqtt") async throws {
        try await browser.start(uri: code)
        connection.statusHandler?(.connected)
        XCTAssertEqual(browser.status, .connected)
    }

    private func ask(_ method: String, _ params: [Any] = []) async -> Answer {
        switch await connection.requestHandler!(method, params) {
        case .result(let result): .result(JSONValue(result) ?? "unreadable")
        case .error(let code, _): .error(code)
        }
    }

    /// Its answer after the user has said something to it.
    private func ask(
        _ method: String, _ params: [Any] = [], line: UInt = #line, _ user: (CorePrompt) -> Void
    ) async throws -> Answer {
        async let answer = ask(method, params)
        for _ in 0..<250 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(20)) }
        let prompt = try XCTUnwrap(browser.prompt, line: line)
        XCTAssertEqual(prompt.site, .pairedBrowser, line: line)
        user(prompt)
        return await answer
    }

    func testTheLinkInWhatWasScanned() {
        for (text, link) in [
            (" openlv://abc@1?p=mqtt ", "openlv://abc@1?p=mqtt"),
            // Behind the page the code leads to, and that page's "Open in Freedom".
            ("https://freedom.example.eth.limo/#openlv://abc@1?h=x&s=wss%3A%2F%2Fbroker%2Fmqtt", "openlv://abc@1?h=x&s=wss://broker/mqtt"),
            ("freedom://openlv#openlv%3A%2F%2Fabc%401%3Fp%3Dmqtt", "openlv://abc@1?p=mqtt"),
            ("https://example.com/#not-a-session", nil), ("hello", nil),
        ] {
            XCTAssertEqual(PairedBrowser.link(in: text), link, text)
        }
    }

    /// Each question of its own, and nothing of it stays.
    func testTheComputerConnectsAndHasThingsSigned() async throws {
        try await phone.wallet.addAccount(named: "Savings")
        try await scan()
        var answer = await ask("eth_accounts")
        XCTAssertEqual(answer, .result([]))
        answer = await ask("eth_getBalance", [TestPhrase.address, "latest"])
        XCTAssertEqual(answer, .error(4200))
        answer = try await ask("eth_requestAccounts") { $0.decide(.rejected) }
        XCTAssertEqual(answer, .error(4001))
        answer = try await ask("eth_requestAccounts") { prompt in
            guard case .connect(let view) = prompt.kind else { return XCTFail("\(prompt.kind)") }
            XCTAssertEqual(view.accounts.map(\.address), [TestPhrase.address, TestPhrase.second])
            prompt.decide(.approved(["walletIndex": 1]))
        }
        XCTAssertEqual(answer, .result([.string(TestPhrase.second)]))
        XCTAssertEqual(phone.sites.all, [], "it isn't a site")

        // Whichever of the wallets it names, also one that isn't connected.
        for account in [TestPhrase.address, TestPhrase.second] {
            answer = try await ask("personal_sign", ["0x68656c6c6f", account]) { prompt in
                guard case .sign(let view) = prompt.kind else { return XCTFail("\(prompt.kind)") }
                XCTAssertEqual(view.account.address, account)
                XCTAssertEqual(view.message?.text, "hello")
                XCTAssertFalse(view.offersAlways)
                prompt.decide(.approved(["alwaysAllow": false]))
            }
            guard case .result(.string(let signature)) = answer else { return XCTFail("\(answer)") }
            XCTAssertEqual(try PersonalSignature.signer(of: "hello", signature), account)
        }
        answer = await ask("personal_sign", ["0x68656c6c6f", "0x9999999999999999999999999999999999999999"])
        XCTAssertEqual(answer, .error(-32602))

        try await scan("openlv://two@1?p=mqtt")
        answer = await ask("eth_accounts")
        XCTAssertEqual(answer, .result([]), "another session")
        XCTAssertEqual(connection.started, ["openlv://one@1?p=mqtt", "openlv://two@1?p=mqtt"])
    }

    /// The network is the session's, and the app's stays.
    func testAPaymentForTheComputer() async throws {
        try await scan()
        let elsewhere = await ask("eth_sendTransaction", [["from": TestPhrase.address, "to": TestPhrase.second, "value": "0x5", "chainId": "0x1"]])
        XCTAssertEqual(elsewhere, .error(-32602))
        var switched = await ask("wallet_switchEthereumChain", [["chainId": "0x1"]])
        XCTAssertEqual(switched, .result(.null))
        XCTAssertEqual(phone.selected, 100)
        switched = await ask("wallet_switchEthereumChain", [["chainId": "0x539"]])
        XCTAssertEqual(switched, .error(4902))
        switched = await ask("wallet_switchEthereumChain", [["chainId": "0x64"]])
        XCTAssertEqual(switched, .result(.null))

        let paid = try await ask("eth_sendTransaction", [["from": TestPhrase.address, "to": TestPhrase.second, "value": "0x5", "chainId": "0x64"]]) { prompt in
            guard case .send(let view) = prompt.kind else { return XCTFail("\(prompt.kind)") }
            XCTAssertEqual([view.tx.to, view.tx.value], [TestPhrase.second, "5"])
            XCTAssertFalse(view.alwaysAllow)
            prompt.decide(.approved(["alwaysAllow": false]))
        }
        XCTAssertEqual(paid, .result(.string(ScriptedNode.hash(of: try XCTUnwrap(phone.node.sent.first)))))
        for _ in 0..<100 where phone.payments.history.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(phone.payments.history.map(\.origin), [SiteIdentity.pairedBrowser.key])
    }

    /// The question goes with the connection, whoever ends it.
    func testTheConnectionEndsWhileTheUserIsAsked() async throws {
        let ends: [(String, @MainActor () async throws -> Void)] = [
            ("the user ends it", { self.browser.stop() }),
            ("the computer is gone", { self.connection.statusHandler?(.disconnected(reason: nil)) }),
            ("another code is scanned", { try await self.scan() }),
        ]
        for (what, end) in ends {
            try await scan()
            async let answer = ask("personal_sign", ["0x68656c6c6f", TestPhrase.address])
            for _ in 0..<250 where browser.prompt == nil { try await Task.sleep(for: .milliseconds(20)) }
            let prompt = try XCTUnwrap(browser.prompt, what)
            let other = await ask("eth_requestAccounts")
            XCTAssertEqual(other, .error(-32002), what)
            try await end()
            prompt.decide(.approved(["alwaysAllow": false]))
            let signed = await answer
            guard case .error = signed else { return XCTFail("\(what): \(signed)") }
            XCTAssertNil(browser.prompt, what)
        }
        browser.stop()
        XCTAssertEqual(browser.status, .idle)
        let gone = await ask("eth_chainId")
        XCTAssertEqual(gone, .error(4900))
    }

    /// openlv ends a session that never came about with "disconnected".
    func testAConnectionThatNeverCameAbout() async throws {
        try await browser.start(uri: "openlv://one@1?p=mqtt")
        XCTAssertEqual(browser.status, .connecting)
        connection.statusHandler?(.disconnected(reason: "Timed out"))
        XCTAssertEqual(browser.status, .failed("Timed out"))
        try await browser.start(uri: "openlv://two@1?p=mqtt")
        connection.statusHandler?(.failed("Unsupported signaling protocol"))
        connection.statusHandler?(.disconnected(reason: "Signaling failed"))
        XCTAssertEqual(browser.status, .failed("Unsupported signaling protocol"))
        connection.fails = true
        do {
            try await browser.start(uri: "openlv://three@1?p=mqtt")
            XCTFail("it can't")
        } catch {}
        XCTAssertEqual(browser.status, .failed("Couldn't start the connection."))
        XCTAssertFalse(browser.isActive)
    }
}
