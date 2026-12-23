import XCTest
@testable import Freedom

/// Back/Forward onto an ENS-backed history entry looks the name up again
/// (desktop #86). The classification of what counts as ENS-backed is
/// here; `NamedPageTabTests` has the traversal.
final class HistoryReverifyTests: XCTestCase {
    func testENSBackedEntriesAreRecognizedInEveryCodecForm() {
        for raw in ["bzz://vitalik.eth/", "bzz://vitalik.eth/blog/post?x=1", "ipfs://vitalik.eth/",
                    "ipns://vitalik.eth/docs", "ens://vitalik.eth", "https://vitalik.eth/"] {
            XCTAssertEqual(BrowserURL.classify(URL(string: raw)!)?.name, "vitalik.eth", raw)
        }
        XCTAssertEqual(BrowserURL.classify(URL(string: "bzz://Swarm.ETH/")!)?.name, "swarm.eth", "names are lowercased")
    }

    func testPlainEntriesAreNotReverified() {
        for raw in ["https://example.com/", "bzz://" + String(repeating: "ab", count: 32) + "/",
                    "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi/",
                    "http://localhost:8080/", "about:blank"] {
            XCTAssertNil(BrowserURL.classify(URL(string: raw)!)?.name, raw)
        }
    }
}
