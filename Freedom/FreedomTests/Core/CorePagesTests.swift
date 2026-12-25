import CoreKit
@testable import Freedom
import XCTest

/// `window.ethereum` over the real engine: which page asks, what the user is
/// shown, and what becomes of the answer.
@MainActor
final class CorePagesTests: XCTestCase {
    /// A tab that shows what it is asked to, and answers as it is told.
    private final class Tab: PageHost {
        var document: PageDocument?
        var prompt: CorePrompt? { didSet { if let prompt { asked(prompt) } } }
        var heard: [PageEvent] = []
        var asked: (CorePrompt) -> Void = { _ in XCTFail("nothing to ask") }

        init(_ url: String?, _ navigation: Int) { load(url, navigation) }

        func load(_ url: String?, _ navigation: Int) {
            document = PageDocument(navigation: navigation, at: url.flatMap(URL.init(string:)))
        }

        func hear(_ event: PageEvent) { heard.append(event) }
    }

    private var phone: ScriptedPhone!
    private var pages: CorePages { phone.pages }
    private var sites: SiteConnections { phone.sites }
    private var wallet: PhoneWallet { phone.wallet }

    private let accounts: JSONValue = [.string(TestPhrase.address)]

    override func setUp() async throws { phone = try await ScriptedPhone() }

    override func tearDown() async throws {
        await phone.end()
        phone = nil
    }

    private func eventually(_ note: String, line: UInt = #line, _ isSo: () -> Bool) async throws {
        for _ in 0..<100 where !isSo() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(isSo(), note, line: line)
    }

    /// Connected to the first account.
    private func connect(_ tab: Tab) async throws {
        tab.asked = { $0.decide(.approved(["walletIndex": 0])) }
        let answer = await pages.request("eth_requestAccounts", nil, from: tab)
        XCTAssertEqual(answer, .result(accounts))
        tab.asked = { _ in XCTFail("nothing to ask") }
        try await eventually("the page hears of it") { tab.heard.count == 2 }
        tab.heard = []
    }

    func testAPageIsConnected() async throws {
        let tab = Tab("https://app.example/swap", 1), other = Tab("https://other.example", 2)
        var answer = await pages.request("eth_accounts", nil, from: tab)
        XCTAssertEqual(answer, .result([]))
        answer = await pages.request("eth_accounts", nil, from: other)
        XCTAssertEqual(answer, .result([]))
        answer = await pages.request("eth_chainId", nil, from: tab)
        XCTAssertEqual(answer, .result("0x64"))

        tab.asked = { $0.decide(.rejected) }
        answer = await pages.request("eth_requestAccounts", nil, from: tab)
        guard case .error(let refusal) = answer, refusal.code == 4001 else { return XCTFail("\(answer)") }
        XCTAssertEqual(sites.all, [])

        try await wallet.addAccount(named: "Savings")
        tab.asked = { prompt in
            XCTAssertEqual(prompt.site, .page(OriginIdentity(key: "https://app.example", scheme: .https)))
            guard case .connect(let view) = prompt.kind else { return XCTFail("\(prompt.kind)") }
            XCTAssertEqual(view.accounts.map(\.name), ["Main Wallet", "Savings"])
            XCTAssertEqual(view.accounts.map(\.address), [TestPhrase.address, TestPhrase.second])
            XCTAssertEqual(view.defaultIndex, 1, "the active one")
            XCTAssertEqual(view.chain.name, "Gnosis Chain")
            prompt.decide(.approved(["walletIndex": 0]))
            prompt.decide(.rejected)
        }
        answer = await pages.request("eth_requestAccounts", nil, from: tab)
        XCTAssertEqual(answer, .result(accounts))
        XCTAssertNil(tab.prompt)
        try await eventually("the page hears of it") { tab.heard.count == 2 }
        XCTAssertEqual(tab.heard, [.accountsChanged([TestPhrase.address]), .connect(chainID: 100)])
        XCTAssertEqual(other.heard, [])
        XCTAssertEqual(sites.all.map(\.origin), ["https://app.example"])
        XCTAssertEqual(sites["https://app.example"].flatMap(sites.address), TestPhrase.address)

        // It keeps the wallet it was connected with, and isn't asked again.
        tab.asked = { _ in XCTFail("it is connected") }
        try await wallet.activate(0)
        answer = await pages.request("eth_requestAccounts", nil, from: tab)
        XCTAssertEqual(answer, .result(accounts))
        answer = await pages.request("eth_accounts", nil, from: other)
        XCTAssertEqual(answer, .result([]))

        tab.heard = []
        try await sites.disconnect("https://app.example")
        XCTAssertEqual(sites.all, [])
        XCTAssertEqual(tab.heard, [.accountsChanged([])])
        answer = await pages.request("eth_accounts", nil, from: tab)
        XCTAssertEqual(answer, .result([]))
    }

    func testAMessageIsSigned() async throws {
        let tab = Tab("https://app.example", 1)
        let hello: JSONValue = ["0x68656c6c6f", .string(TestPhrase.address)]
        var answer = await pages.request("personal_sign", hello, from: tab)
        guard case .error(let refusal) = answer, refusal.code == 4100 else { return XCTFail("\(answer)") }
        try await connect(tab)

        tab.asked = { prompt in
            guard case .sign(let view) = prompt.kind else { return XCTFail("\(prompt.kind)") }
            XCTAssertEqual(view.message?.text, "hello")
            XCTAssertEqual(view.account.address, TestPhrase.address)
            XCTAssertTrue(view.offersAlways)
            prompt.decide(.approved(["alwaysAllow": false]))
        }
        answer = await pages.request("personal_sign", hello, from: tab)
        guard case .result(.string(let signature)) = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(try PersonalSignature.signer(of: "hello", signature), TestPhrase.address)

        tab.asked = { $0.decide(.rejected) }
        answer = await pages.request("personal_sign", hello, from: tab)
        guard case .error(let refusal) = answer, refusal.code == 4001 else { return XCTFail("\(answer)") }

        // "Always allow", which the user can take back.
        tab.asked = { $0.decide(.approved(["alwaysAllow": true])) }
        _ = await pages.request("personal_sign", hello, from: tab)
        tab.asked = { _ in XCTFail("it is allowed") }
        answer = await pages.request("personal_sign", hello, from: tab)
        XCTAssertEqual(answer, .result(.string(signature)))
        try await eventually("it shows") { sites["https://app.example"]?.signsAlways == true }
        try await sites.stopSigning("https://app.example")
        XCTAssertEqual(sites["https://app.example"]?.signsAlways, false)
        XCTAssertEqual(tab.heard, [], "it is connected as before")
        var asked = 0
        tab.asked = { asked += 1; $0.decide(.rejected) }
        _ = await pages.request("personal_sign", hello, from: tab)
        XCTAssertEqual(asked, 1)
    }

    func testTypedDataIsShownInWords() async throws {
        let tab = Tab("https://app.example", 1)
        try await connect(tab)
        let data = """
        {"types":{"EIP712Domain":[{"name":"name","type":"string"},{"name":"chainId","type":"uint256"}],
        "Person":[{"name":"name","type":"string"},{"name":"wallets","type":"address[]"}],
        "Mail":[{"name":"to","type":"Person"},{"name":"amount","type":"uint256"},{"name":"notes","type":"string[]"}]},
        "primaryType":"Mail","domain":{"name":"Ether Mail","chainId":1},
        "message":{"to":{"name":"Bob","wallets":["\(TestPhrase.address)"]},"amount":"9007199254740993","notes":[],"hidden":1}}
        """
        tab.asked = { prompt in
            guard case .sign(let view) = prompt.kind, let typed = view.typedData else { return XCTFail("\(prompt.kind)") }
            let text = TypedDataText(view: typed.view)
            XCTAssertEqual(text.text, """
            Domain:
              name: Ether Mail
              chainId: 1

            Mail:
              to (Person):
                name: Bob
                wallets (address[]):
                  [0]: \(TestPhrase.address.lowercased())
              amount: 9007199254740993
              notes (string[]): (empty)
            """)
            XCTAssertEqual(text.ignored, "The site also sent this field, which isn't signed: hidden")
            XCTAssertEqual(
                text.warnings(typed.warnings, network: view.chain, names: view.chains ?? [:]),
                ["This data is for Ethereum (chain 1), but the site is on Gnosis Chain (chain 100)."]
            )
            prompt.decide(.rejected)
        }
        let answer = await pages.request("eth_signTypedData_v4", [.string(TestPhrase.address), .string(data)], from: tab)
        guard case .error(let refusal) = answer, refusal.code == 4001 else { return XCTFail("\(answer)") }
    }

    /// The question ends with its page, whatever the user says then.
    func testAPageThatHasGone() async throws {
        let tab = Tab("https://app.example", 1)
        try await connect(tab)
        tab.asked = { prompt in
            tab.load("https://other.example", 2)
            prompt.decide(.approved(["alwaysAllow": false]))
        }
        let hello: JSONValue = ["0x68656c6c6f", .string(TestPhrase.address)]
        var answer = await pages.request("personal_sign", hello, from: tab)
        guard case .error = answer else { return XCTFail("\(answer)") }
        tab.asked = { _ in XCTFail("nothing to ask") }
        answer = await pages.request("eth_accounts", nil, from: tab)
        XCTAssertEqual(answer, .result([]), "the next page is another site")

        // The same address once more is another document too.
        tab.load("https://app.example", 3)
        tab.asked = { prompt in
            tab.load("https://app.example", 4)
            prompt.decide(.approved(["alwaysAllow": false]))
        }
        answer = await pages.request("personal_sign", hello, from: tab)
        guard case .error = answer else { return XCTFail("\(answer)") }
    }

    func testOneQuestionAtATime() async throws {
        let tab = Tab("https://app.example", 1)
        var open: CorePrompt?
        tab.asked = { open = $0 }
        async let first = pages.request("eth_requestAccounts", nil, from: tab)
        try await eventually("it is asked") { open != nil }
        let second = await pages.request("eth_requestAccounts", nil, from: tab)
        guard case .error(let refusal) = second, refusal.code == -32002 else { return XCTFail("\(second)") }
        open?.decide(.approved(["walletIndex": 0]))
        let answer = await first
        XCTAssertEqual(answer, .result(accounts))
    }

    func testAnotherNetwork() async throws {
        let tab = Tab("https://app.example", 1)
        let contract = Tab("web3://0x0000000000000000000000000000000000000abc.eip155-1/", 2)
        try await connect(tab)
        var answer = await pages.request("eth_chainId", nil, from: contract)
        XCTAssertEqual(answer, .result("0x1"))
        // It hears of it once, however many pages the tab has shown.
        tab.load("https://app.example/other", 3)
        answer = await pages.request("wallet_switchEthereumChain", [["chainId": "0x1"]], from: tab)
        XCTAssertEqual(answer, .result(.null))
        XCTAssertEqual(phone.selected, 1)
        XCTAssertEqual(tab.heard, [.chainChanged(1)])
        XCTAssertEqual(contract.heard, [], "an app in a contract has its own")
        answer = await pages.request("wallet_switchEthereumChain", [["chainId": "0x2"]], from: tab)
        guard case .error(let refusal) = answer, refusal.code == 4902 else { return XCTFail("\(answer)") }
        XCTAssertEqual(phone.selected, 1)
    }

    /// The page gets the hash, once a node has it.
    func testAPaymentForASite() async throws {
        let tab = Tab("https://app.example", 1)
        try await connect(tab)
        phone.node.change { $0.estimate = 50_000 }
        let payment: JSONValue = [["from": .string(TestPhrase.address), "to": .string(TestPhrase.second), "value": "0xde0b6b3a7640000", "data": "0x12345678"]]
        tab.asked = { prompt in
            guard case .send(let view) = prompt.kind else { return XCTFail("\(prompt.kind)") }
            XCTAssertEqual(view.account.address, TestPhrase.address)
            XCTAssertEqual(view.chain, NetworkView(id: 100, name: "Gnosis Chain", symbol: "xDAI"))
            XCTAssertEqual(view.tx, .init(to: TestPhrase.second, value: "1000000000000000000", data: "0x12345678"))
            XCTAssertNotNil(view.fee?.estimate)
            XCTAssertEqual(view.feeCheck?.comparable, true)
            XCTAssertEqual(view.feeCheck?.above, false)
            XCTAssertFalse(view.feeAskAgain)
            XCTAssertTrue(view.alwaysAllow)
            prompt.decide(.approved(["alwaysAllow": false]))
        }
        let answer = await pages.request("eth_sendTransaction", payment, from: tab)
        XCTAssertEqual(phone.node.sent.count, 1)
        XCTAssertEqual(answer, .result(.string(ScriptedNode.hash(of: try XCTUnwrap(phone.node.sent.first)))))
        try await eventually("it is in the history") { !phone.payments.history.isEmpty }
        XCTAssertEqual(phone.payments.history.map(\.origin), ["https://app.example"])
        XCTAssertEqual(phone.payments.history.map(\.kind), [.site])

        tab.asked = { $0.decide(.rejected) }
        let no = await pages.request("eth_sendTransaction", payment, from: tab)
        guard case .error(let refusal) = no, refusal.code == 4001 else { return XCTFail("\(no)") }
        XCTAssertEqual(phone.node.sent.count, 1)
    }

    /// An opaque address has no permissions.
    func testAPageWithoutAnOrigin() async {
        let tab = Tab(nil, 1)
        var answer = await pages.request("eth_accounts", nil, from: tab)
        XCTAssertEqual(answer, .result([]))
        answer = await pages.request("eth_requestAccounts", nil, from: tab)
        guard case .error(let refusal) = answer, refusal.code == 4100 else { return XCTFail("\(answer)") }
    }

    // MARK: - Words

    func testNoAddressOfAServerLeaves() {
        let endpoints = CoreEndpoints()
        endpoints.allowForChains([
            .init(url: URL(string: "https://mainnet.example/v3/0123456789abcdef0123")!, purpose: .chain(1)),
            .init(url: URL(string: "https://gnosis.example/?apikey=fedcba9876543210")!, purpose: .chain(100)),
        ])
        for (text, without) in [
            ("execution reverted", "execution reverted"),
            ("bad key 0123456789abcdef0123.", "bad key …."),
            ("bad key fedcba9876543210", "bad key …"),
            ("POST https://mainnet.example/v3/0123456789abcdef0123 failed", "POST https://mainnet.example failed"),
            ("see \"https://user:pass@other.example:8545/a/b?c=d#e\"", "see \"https://other.example:8545\""),
            ("see wss://other.example", "see wss://other.example"),
        ] {
            XCTAssertEqual(endpoints.withoutSecrets(text), without)
        }
    }

    /// What could hide something is shown as bytes.
    func testAMessageThatCanBeRead() {
        func text(_ string: String) -> String? {
            SignView.Message(hex: "0x" + Data(string.utf8).map { String(format: "%02x", $0) }.joined(), rawHash: false).text
        }
        for shown in ["hello", "Grüße\nan 👩‍👩‍👧 alle\t!", ""] { XCTAssertEqual(text(shown), shown) }
        for hides in ["a\u{202E}b", "a\u{0}b", "a\u{200B}b", "\u{1B}[2J"] { XCTAssertNil(text(hides)) }
        XCTAssertNil(SignView.Message(hex: "0xff", rawHash: false).text)
    }
}
