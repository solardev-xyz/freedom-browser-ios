import XCTest
@testable import Freedom

/// What the loader makes of the engine's answer: who vouches for the page,
/// or why there is none. How the engine gets it is `CoreChainTests`'.
@MainActor
final class OnchainAppLoaderTests: XCTestCase {
    private var bundle: ChainStackBundle!
    private let zswap = OnchainAppRef(address: "0x00000095643CFfA7D9fae407a84dfCB6406456c6", chainID: 1)!

    override func setUp() async throws { bundle = try ChainStackBundle() }

    private func load(_ page: Result<ChainDocument, ChainFailure>, of app: OnchainAppRef? = nil) async -> Result<OnchainAppDocument, OnchainAppError> {
        bundle.chains.page = page
        do {
            return .success(try await OnchainAppLoader(chains: bundle.chains, chainStore: bundle.chainStore).load(app ?? zswap))
        } catch { return .failure(error as! OnchainAppError) }
    }

    func testAPageComesWithItsProvenance() async throws {
        for (standing, isTrusted, hasConflict) in [
            (ChainDocument.Standing.trusted, true, false), (.untrusted, false, false), (.conflict, false, true),
        ] {
            let page = ChainDocument(html: "<p>app</p>", hash: "0xab", standing: standing, trust: TestTrust.direct())
            let document = try await load(.success(page)).get()
            XCTAssertEqual(document.html, "<p>app</p>")
            XCTAssertEqual(document.provenance.htmlHash, "0xab")
            XCTAssertEqual(document.provenance.networkName, "Ethereum")
            XCTAssertEqual(document.provenance.source, "a.example")
            XCTAssertEqual(document.provenance.isTrusted, isTrusted)
            XCTAssertEqual(document.provenance.hasConflict, hasConflict)
        }
    }

    func testWhyThereIsNoPage() async {
        for (failure, error) in [
            (ChainFailure(message: "execution reverted", code: 3), OnchainAppError.notAnApp(detail: "execution reverted")),
            (.init(message: "reverted", data: "0x"), .notAnApp(detail: "reverted")),
            (.init(message: "html() returned malformed ABI data", isNoPage: true), .notAnApp(detail: "html() returned malformed ABI data")),
            (.init(message: "too much", isTooLarge: true), .tooLarge),
            (.init(message: "slow", isTimeout: true), .timedOut),
            (.init(message: "all chain sources failed"), .unreachable),
            (.init(message: "internal error", code: -32603), .unreachable),
        ] {
            let seen = await load(.failure(failure))
            XCTAssertEqual(seen, .failure(error), failure.message)
        }
        let elsewhere = await load(.failure(.unreadable), of: OnchainAppRef(address: zswap.address, chainID: 424242)!)
        XCTAssertEqual(elsewhere, .failure(.unknownChain(chainID: 424242)))
    }

    // MARK: - Approvals

    /// `async` on purpose: a `@MainActor` class released at the end of a
    /// synchronous test method trips the back-deployed isolated-deinit
    /// shim (malloc "pointer being freed was not allocated"); the async
    /// path releases it on the actor.
    func testApprovalsAreKeyedByExactBytesAndBounded() async {
        let approvals = OnchainApprovals()
        let trust = TestTrust.direct()
        let a = OnchainAppProvenance(app: zswap, networkName: "Ethereum", htmlHash: "0xa", standing: .untrusted, trust: trust)
        let b = OnchainAppProvenance(app: zswap, networkName: "Ethereum", htmlHash: "0xb", standing: .untrusted, trust: trust)
        XCTAssertFalse(approvals.isApproved(a))
        approvals.approve(a)
        XCTAssertTrue(approvals.isApproved(a))
        XCTAssertFalse(approvals.isApproved(b), "changed bytes warn again")
        // Same hash on another chain is a different app.
        let other = OnchainAppProvenance(app: OnchainAppRef(address: zswap.address, chainID: 100)!, networkName: "Gnosis", htmlHash: a.htmlHash, standing: .untrusted, trust: trust)
        XCTAssertFalse(approvals.isApproved(other))
        for i in 0..<OnchainApprovals.capacity {
            approvals.approve(OnchainAppProvenance(app: zswap, networkName: "", htmlHash: "0x\(i)", standing: .untrusted, trust: trust))
        }
        XCTAssertFalse(approvals.isApproved(a), "oldest entry evicted at capacity")
    }
}
