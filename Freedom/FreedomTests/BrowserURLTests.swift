import XCTest
@testable import Freedom

final class BrowserURLTests: XCTestCase {
    func testBareEthNameParsesAsENS() {
        guard case .ens(let name, let path, _) = BrowserURL.parse("vitalik.eth") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "")
    }

    func testEnsSchemeLiteralParses() {
        guard case .ens(let name, _, _) = BrowserURL.parse("ens://swarmit.eth") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "swarmit.eth")
    }

    func testHttpsOnEthHostRedirectsToENS() {
        // No DNS `.eth` TLD exists — treat as ENS regardless of scheme.
        guard case .ens(let name, _, _) = BrowserURL.parse("https://vitalik.eth") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
    }

    func testENSCaseNormalizesToLowercase() {
        guard case .ens(let name, _, _) = BrowserURL.parse("VITALIK.ETH") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
    }

    func testENSUrlDisplaysAsEnsScheme() {
        let ens = BrowserURL.ens(name: "vitalik.eth")
        XCTAssertEqual(ens.url.absoluteString, "ens://vitalik.eth")
    }

    func testClassifyRoundTripsENSUrl() {
        let url = URL(string: "ens://vitalik.eth")!
        guard case .ens(let name, _, _) = BrowserURL.classify(url) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
    }

    func testHttpsOnRegularHostStaysWeb() {
        guard case .web(let url) = BrowserURL.parse("example.com") else {
            return XCTFail()
        }
        XCTAssertEqual(url.absoluteString, "https://example.com")
    }

    func testBzzSchemeStillClassifies() {
        let hex = String(repeating: "a", count: 64)
        guard case .bzz = BrowserURL.parse("bzz://\(hex)") else {
            return XCTFail()
        }
    }

    // MARK: - .wei / .gwei names (WNS / GNS)

    func testBareWeiNameParsesAsENS() {
        guard case .ens(let name, let path, _) = BrowserURL.parse("wns.wei") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "wns.wei")
        XCTAssertEqual(path, "")
    }

    func testBareGweiNameNormalizesCase() {
        guard case .ens(let name, _, _) = BrowserURL.parse("Apoorv.GWEI") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "apoorv.gwei")
    }

    func testWeiNameWithPathRoutesToENS() {
        guard case .ens(let name, let path, _) = BrowserURL.parse("wns.wei/docs") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "wns.wei")
        XCTAssertEqual(path, "/docs")
    }

    func testIpfsOnWeiHostRoutesToENSWithPath() {
        let url = URL(string: "ipfs://wns.wei/x?y=1#z")!
        guard case .ens(let name, let path, _) = BrowserURL.classify(url) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "wns.wei")
        XCTAssertEqual(path, "/x?y=1#z")
    }

    /// `.box` deliberately stays on plain https — it's a real DNS TLD,
    /// unlike .eth/.wei/.gwei which have no DNS equivalent. See
    /// `NameSystem.navigableSuffixes`.
    func testBoxNameStaysWeb() {
        guard case .web = BrowserURL.parse("myapp.box") else {
            return XCTFail()
        }
    }

    // MARK: - Path preservation through `.eth`-host rewrite

    func testBzzOnEthHostRoutesToENSWithPath() {
        // Bookmarks/history/tab-restore store the resolved transport URL.
        // `classify` must re-route it through `.ens` so the BrowserTab-level
        // resolve runs (populating `currentTrust` for the shield) AND the
        // sub-path survives the round-trip to the resolved transport.
        let url = URL(string: "bzz://vitalik.eth/blog/post1")!
        guard case .ens(let name, let path, _) = BrowserURL.classify(url) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "/blog/post1")
    }

    func testIpfsOnEthHostPreservesQueryAndFragment() {
        let url = URL(string: "ipfs://vitalik.eth/x?y=1#z")!
        guard case .ens(let name, let path, _) = BrowserURL.classify(url) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "/x?y=1#z")
    }

    func testIpnsOnEthHostRoutesToENS() {
        let url = URL(string: "ipns://vitalik.eth/foo")!
        guard case .ens(let name, let path, _) = BrowserURL.classify(url) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "/foo")
    }

    func testBzzOnNonEthHostStaysAsBzz() {
        // Sanity-check the .eth rewrite is host-gated — a 64-char hex
        // swarm ref must still classify as `.bzz`.
        let hex = String(repeating: "a", count: 64)
        let url = URL(string: "bzz://\(hex)")!
        guard case .bzz = BrowserURL.classify(url) else {
            return XCTFail()
        }
    }

    func testParseBareEthNameWithPath() {
        // Typing `vitalik.eth/blog` in the address bar should reach
        // `/blog` after resolution, not root.
        guard case .ens(let name, let path, _) = BrowserURL.parse("vitalik.eth/blog") else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "/blog")
    }

    /// `URLComponents` ends the app over a tail that isn't encoded.
    func testATypedPathIsEncoded() throws {
        for (typed, tail) in [
            ("foo.eth/für", "/f%C3%BCr"), ("ens://foo.eth/a b?c=d e#ü", "/a%20b?c=d%20e#%C3%BC"),
            ("🦇.eth/<b>?\"x\"=1", "/%3Cb%3E?%22x%22=1"), ("foo.gwei/f%C3%BCr", "/f%C3%BCr"), ("foo.tez/ü", "/%C3%BC"),
            ("foo.eth?ü", "?%C3%BC"), ("foo.eth#ü#ü", "#%C3%BC%23%C3%BC"), ("ens://foo.eth", ""),
            ("foo.eth/a%20b/ü", "/a%20b/%C3%BC"), ("foo.eth/x?c=d%2Fü#%23ü", "/x?c=d%2F%C3%BC#%23%C3%BC"),
            ("foo.eth/%zzü", "/%25zz%C3%BC"), ("foo.eth/%", "/%25"), ("foo.eth/?a[]=1", "/?a%5B%5D=1"),
            ("foo.tez/path?#a", "/path?#a"), ("ens://foo.eth/ü?#a", "/%C3%BC?#a"), ("foo.eth/a/../b?", "/a/../b?"),
        ] {
            let url = try XCTUnwrap(BrowserURL.parse(typed), typed)
            let path = switch url {
            case .ens(_, let path, _): path
            case .tez(_, let path): path
            default: "none"
            }
            XCTAssertEqual(path, tail, typed)
            XCTAssertNotNil(URL(string: "ens://name" + path, encodingInvalidCharacters: false), typed)
            _ = url.url
        }
    }

    func testEnsURLRoundTripPreservesPath() {
        // .ens → .url → classify → .ens — path survives a write-read cycle
        // through the pseudo `ens://` form used for in-flight display +
        // legacy storage.
        let original = BrowserURL.ens(name: "vitalik.eth", path: "/blog?q=1#a")
        guard case .ens(let name, let path, _) = BrowserURL.classify(original.url) else {
            return XCTFail()
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "/blog?q=1#a")
    }

    /// Desktop "typed scheme is an assertion": `bzz://name.eth` must
    /// land on bzz; bare names, `ens://` and `https://` accept any
    /// transport.
    func testTypedSchemeIsCarriedAsACodecAssertion() throws {
        guard case .ens(let name, let path, let codec) = BrowserURL.classify(URL(string: "bzz://vitalik.eth/blog")!) else {
            return XCTFail("expected .ens")
        }
        XCTAssertEqual(name, "vitalik.eth")
        XCTAssertEqual(path, "/blog")
        XCTAssertEqual(codec, .bzz)
        guard case .ens(_, _, let ipfs) = BrowserURL.classify(URL(string: "ipfs://vitalik.eth")!) else { return XCTFail("expected .ens") }
        XCTAssertEqual(ipfs, .ipfs)
        guard case .ens(_, _, let ipns) = BrowserURL.parse("ipns://vitalik.eth/x") else { return XCTFail("expected .ens") }
        XCTAssertEqual(ipns, .ipns)
        for raw in ["ens://vitalik.eth", "https://vitalik.eth", "vitalik.eth", "VITALIK.ETH/blog"] {
            guard case .ens(_, _, let none) = BrowserURL.parse(raw) else { return XCTFail("expected .ens for \(raw)") }
            XCTAssertNil(none, raw)
        }
        // The assertion rides along without changing the stored form.
        XCTAssertEqual(BrowserURL.ens(name: "vitalik.eth", path: "/blog", codec: .bzz).url.absoluteString, "ens://vitalik.eth/blog")
        XCTAssertNotEqual(BrowserURL.ens(name: "vitalik.eth", codec: .bzz), BrowserURL.ens(name: "vitalik.eth"))
    }
}
