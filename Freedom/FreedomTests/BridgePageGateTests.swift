import XCTest
@testable import Freedom

/// `BridgePageGate`'s pure parts: request-id tagging across documents and
/// the sender-origin match. `admit(_:)` itself needs a real
/// `WKScriptMessage`, which tests can't construct; it was checked end to
/// end on the simulator (sub-frame and departing-page requests dropped).
///
/// Tests that create a gate are `async`: a `@MainActor` object released at
/// the end of a synchronous XCTest crashes the runner ("pointer being freed
/// was not allocated").
@MainActor
final class BridgePageGateTests: XCTestCase {

    // MARK: - Tagging

    func testTagRoundTripsThePageIDAndGeneration() throws {
        let tagged = try XCTUnwrap(BridgePageGate.tag(pageID: 7, generation: 3))
        XCTAssertEqual(BridgePageGate.pageID(of: tagged), 7)
        XCTAssertEqual(BridgePageGate.generation(of: tagged), 3)
    }

    func testGenerationZeroLeavesThePageIDUnchanged() {
        // The test-init bridges and the OpenLV engine run without a gate;
        // their ids must mean the same thing as before.
        XCTAssertEqual(BridgePageGate.tag(pageID: 42, generation: 0), 42)
    }

    func testIDsOutsideThirtyTwoBitsAreRefused() {
        XCTAssertNil(BridgePageGate.tag(pageID: -1, generation: 0))
        XCTAssertNil(BridgePageGate.tag(pageID: 1 << 32, generation: 0))
        XCTAssertNotNil(BridgePageGate.tag(pageID: (1 << 32) - 1, generation: 0))
    }

    func testLargestPageIDKeepsItsGeneration() throws {
        let tagged = try XCTUnwrap(BridgePageGate.tag(pageID: (1 << 32) - 1, generation: 5))
        XCTAssertEqual(BridgePageGate.generation(of: tagged), 5)
        XCTAssertEqual(BridgePageGate.pageID(of: tagged), (1 << 32) - 1)
    }

    func testGenerationWrapsWithinThirtyOneBitsAndStaysPositive() throws {
        let tagged = try XCTUnwrap(BridgePageGate.tag(pageID: 1, generation: UInt64(Int32.max) + 1))
        XCTAssertGreaterThanOrEqual(tagged, 0)
        XCTAssertEqual(BridgePageGate.generation(of: tagged), 0)
    }

    func testARequestFromAReplacedDocumentIsNoLongerCurrent() async throws {
        let gate = BridgePageGate()
        let tagged = try XCTUnwrap(BridgePageGate.tag(pageID: 1, generation: gate.generation))
        XCTAssertTrue(gate.isCurrent(tagged))

        gate.documentCommitted(URL(string: "bzz://site.eth/page"))
        XCTAssertEqual(gate.listener?.key, "site.eth")
        XCTAssertFalse(gate.isCurrent(tagged), "a late reply must not reach the next document")
        let next = try XCTUnwrap(BridgePageGate.tag(pageID: 1, generation: gate.generation))
        XCTAssertTrue(gate.isCurrent(next))
        XCTAssertNotEqual(next, tagged, "the new document's request 1 is a different request")
    }

    func testAGateWithoutAPageAdmitsNothing() async {
        XCTAssertNil(BridgePageGate().pageURL())
    }

    // MARK: - Sender origin

    private func matches(_ proto: String, _ host: String, _ port: Int, _ page: String?) -> Bool {
        BridgePageGate.sameOrigin(
            senderProtocol: proto, senderHost: host, senderPort: port,
            pageURL: page.flatMap(URL.init(string:))
        )
    }

    func testSameOriginMatches() {
        XCTAssertTrue(matches("https", "app.example.com", 0, "https://app.example.com/swap?x=1"))
        XCTAssertTrue(matches("bzz", "swarm.eth", 0, "bzz://swarm.eth/index.html"))
        XCTAssertTrue(matches("ipfs", "bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi", 0,
                              "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi/"))
        XCTAssertTrue(matches("web3", "0xabc.eip155-1", 0, "web3://0xabc.eip155-1/"))
        XCTAssertTrue(matches("http", "127.0.0.1", 8601, "http://127.0.0.1:8601/"))
    }

    func testDefaultPortsCompareAsZero() {
        XCTAssertTrue(matches("https", "example.com", 0, "https://example.com:443/"))
        XCTAssertTrue(matches("http", "example.com", 0, "http://example.com:80/"))
        XCTAssertFalse(matches("https", "example.com", 0, "https://example.com:8443/"))
    }

    func testHostsCompareCaseInsensitively() {
        XCTAssertTrue(matches("bzz", "swarm.eth", 0, "bzz://Swarm.ETH/"))
    }

    func testADifferentOriginDoesNotMatch() {
        // The departing page while a navigation to another site is provisional.
        XCTAssertFalse(matches("https", "evil.example", 0, "https://app.uniswap.org/"))
        XCTAssertFalse(matches("http", "127.0.0.1", 8601, "http://127.0.0.1:8602/"))
        XCTAssertFalse(matches("http", "example.com", 0, "https://example.com/"))
        XCTAssertFalse(matches("https", "app.example.com", 0, "https://example.com/"))
    }

    func testOpaqueOriginsAndMissingPagesNeverMatch() {
        XCTAssertFalse(matches("", "", 0, "https://example.com/"))
        XCTAssertFalse(matches("https", "example.com", 0, nil))
        XCTAssertFalse(matches("about", "", 0, "about:blank"))
    }
}
