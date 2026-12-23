import XCTest
@testable import Freedom

/// What counts as a `.tez` name, and where one may be used. freedom-core
/// looks them up (`NamingReplayTests`).
@MainActor
final class TezosDomainsTests: XCTestCase {
    func testNameRulesDoNotTreatTezAsENS() {
        XCTAssertTrue(TezosDomains.isName("docs.example.tez"))
        XCTAssertTrue(TezosDomains.isName("Example.TEZ"))
        XCTAssertFalse(TezosDomains.isName("example.eth"))
        XCTAssertFalse(TezosDomains.isName("bad..tez"))
        XCTAssertFalse(TezosDomains.isName("bad name.tez"))
        XCTAssertFalse(TezosDomains.isName(".tez"))
        XCTAssertFalse(NameSystem.isSupportedName("example.tez"))
        XCTAssertTrue(NameSystem.isDwebName("example.tez"))
    }

    func testBrowserURLAndOriginTreatTezAsANameNotENS() {
        guard case .tez(let name, let path)? = BrowserURL.parse("Example.tez/docs?x=1") else { return XCTFail() }
        XCTAssertEqual(name, "example.tez")
        XCTAssertEqual(path, "/docs?x=1")
        XCTAssertEqual(BrowserURL.parse("example.tez")?.url.absoluteString, "tez://example.tez")
        guard case .tez? = BrowserURL.classify(URL(string: "ipfs://example.tez/page")!) else { return XCTFail() }
        guard case .tez? = BrowserURL.classify(URL(string: "https://example.tez/")!) else { return XCTFail() }
        guard case .tez? = BrowserURL.classify(URL(string: "tez://example.tez/a")!) else { return XCTFail() }
        XCTAssertNil(BrowserURL.parse("ens://example.tez"), "ens://name.tez is not ENS")
        XCTAssertTrue(BrowserURL.parse("example.tez")!.isName)
        XCTAssertEqual(BrowserTab.ensNameToReverify(URL(string: "ipfs://example.tez/x")!), "example.tez")

        let bare = OriginIdentity.from(string: "example.tez/app#/x")!
        XCTAssertEqual(bare.key, "example.tez")
        XCTAssertEqual(bare.scheme, .tez)
        XCTAssertTrue(bare.isEligibleForWallet)
        XCTAssertEqual(OriginIdentity.from(string: "ipfs://example.tez/page")?.key, "example.tez")
        XCTAssertEqual(OriginIdentity.from(string: "tez://example.tez/page")?.key, "example.tez")
        XCTAssertEqual(bare.displayString, "tez://example.tez")
    }
}
