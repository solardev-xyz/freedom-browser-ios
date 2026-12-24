@testable import Freedom
import XCTest

/// Whose a page is, by the address the user sees. The rule is the engine's
/// (freedom-core's design 0012), and the same on the desktop.
final class OriginIdentityTests: XCTestCase {
    private func origin(_ address: String) -> OriginIdentity? { URL(string: address).flatMap(OriginIdentity.init(page:)) }

    func testWhatAPageIsKnownBy() {
        let cid = "bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi", hash = String(repeating: "ab", count: 32)
        for (address, key, scheme) in [
            ("https://app.example.com:443/pool?x#y", "https://app.example.com", OriginIdentity.Scheme.https),
            ("https://APP.example.com:8080/", "https://app.example.com:8080", .https),
            ("http://plain.example.com/a", "http://plain.example.com", .http),
            ("ens://MyApp.eth/#/pool", "myapp.eth", .ens), ("tez://name.tez/a", "name.tez", .tez),
            ("bzz://\(hash)/page", "bzz://\(hash)", .bzz), ("ipfs://\(cid)/docs", "ipfs://\(cid)", .ipfs),
            ("rad://z3gqcJUoA1n9HaHKufZs5FCSGazv5/tree", "rad://z3gqcJUoA1n9HaHKufZs5FCSGazv5", .rad),
            // A name stays the name, wherever its content lies.
            ("ipfs://cowswap.eth/#/swap", "cowswap.eth", .ens), ("ipns://docs.myapp.eth/", "docs.myapp.eth", .ens),
            ("bzz://name.gwei/", "name.gwei", .ens), ("ipfs://name.tez/", "name.tez", .tez),
        ] {
            XCTAssertEqual(origin(address), OriginIdentity(key: key, scheme: scheme), address)
        }
    }

    func testAPageThatIsNobodys() {
        for address in ["data:text/plain,hello", "about:blank", "blob:https://a.example/1"] {
            XCTAssertNil(origin(address), address)
        }
    }

    func testOnlyRemotePlainHttpIsUnencrypted() {
        for (address, isOpen) in [
            ("http://plain.example.com", true), ("http://127.0.0.1:4175", false), ("http://localhost:4175/a", false),
            ("https://app.example.com", false), ("ens://a.eth", false),
        ] {
            XCTAssertEqual(origin(address)?.isUnencryptedRemote, isOpen, address)
        }
    }

    func testWhatTheUserReads() {
        XCTAssertEqual(origin("bzz://foo.eth/x")?.displayString, "ens://foo.eth")
        XCTAssertEqual(origin("ens://foo.tez/x")?.displayString, "tez://foo.tez")
        XCTAssertEqual(origin("https://x.com/y")?.displayString, "https://x.com")
    }

    // MARK: - Whether a message is of the page

    private func isSame(_ scheme: String, _ host: String, _ port: Int, _ page: String?) -> Bool {
        PageBridge.isSameOrigin(senderProtocol: scheme, senderHost: host, senderPort: port, pageURL: page.flatMap(URL.init(string:)))
    }

    func testASenderThatIsThePage() {
        XCTAssertTrue(isSame("https", "app.example.com", 0, "https://app.example.com/swap?x=1"))
        XCTAssertTrue(isSame("https", "app.example.com", 0, "https://APP.example.com:443/"))
        XCTAssertTrue(isSame("bzz", "swarm.eth", 0, "bzz://swarm.eth/index.html"))
        XCTAssertTrue(isSame("web3", "0xabc.eip155-1", 0, "web3://0xabc.eip155-1/"))
        XCTAssertTrue(isSame("http", "127.0.0.1", 8601, "http://127.0.0.1:8601/"))
    }

    func testASenderThatIsNot() {
        XCTAssertFalse(isSame("https", "evil.example", 0, "https://app.example.com/"))
        XCTAssertFalse(isSame("http", "app.example.com", 0, "https://app.example.com/"))
        XCTAssertFalse(isSame("https", "app.example.com", 8443, "https://app.example.com/"))
        XCTAssertFalse(isSame("", "", 0, "https://app.example.com/"), "a sandbox")
        XCTAssertFalse(isSame("https", "app.example.com", 0, nil), "between pages")
    }
}
