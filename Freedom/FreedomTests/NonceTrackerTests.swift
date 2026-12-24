import XCTest
@testable import Freedom

@MainActor
final class NonceTrackerTests: XCTestCase {
    private let address = "0xabcdef"

    private var chainStack: ChainStackBundle!

    override func setUp() async throws {
        try await super.setUp()
        chainStack = try ChainStackBundle()
    }

    /// What the chain says, one answer after the other.
    private func tracker(_ nonces: JSONValue...) -> NonceTracker {
        chainStack.chains.answers["eth_getTransactionCount"] = nonces
        return NonceTracker(rpc: chainStack.rpc)
    }

    func testFirstCallFetchesFromChain() async throws {
        let tracker = tracker("0x5")
        let nonce = try await tracker.next(for: address, on: .gnosis)
        XCTAssertEqual(nonce, 5)
        XCTAssertEqual(chainStack.chains.asked.map(\.params), [[.string(address), "pending"]])
    }

    /// The chain may not count it yet.
    func testATakenNonceIsNotGivenAgain() async throws {
        let tracker = tracker("0x5")
        _ = try await tracker.next(for: address, on: .gnosis)
        XCTAssertTrue(tracker.take(5, for: address, on: .gnosis))
        XCTAssertTrue(tracker.isTaken(5, for: address, on: .gnosis))
        var next = try await tracker.next(for: address, on: .gnosis)
        XCTAssertEqual(next, 6)
        // One a page named itself, before or after it.
        for other in [3, 5, 1_000_000] { XCTAssertFalse(tracker.take(other, for: address, on: .gnosis)) }
        next = try await tracker.next(for: address, on: .gnosis)
        XCTAssertEqual(next, 6)
    }

    func testChainCatchUpSupersedesCache() async throws {
        // Chain eventually sees our broadcast and reports 7 (two sends
        // later). The cache shouldn't artificially hold nonce 6 back.
        let tracker = tracker("0x5", "0x7")
        _ = try await tracker.next(for: address, on: .gnosis)
        XCTAssertTrue(tracker.take(5, for: address, on: .gnosis))
        let next = try await tracker.next(for: address, on: .gnosis)
        XCTAssertEqual(next, 7)
    }

    /// One that wasn't sent leaves its nonce to the next, but takes none
    /// from those before and after it.
    func testANonceGivenBack() async throws {
        let tracker = tracker("0x5")
        _ = try await tracker.next(for: address, on: .gnosis)
        XCTAssertTrue(tracker.take(5, for: address, on: .gnosis))
        XCTAssertTrue(tracker.take(6, for: address, on: .gnosis))
        tracker.giveBack(6, for: address, on: .gnosis)
        var next = try await tracker.next(for: address, on: .gnosis)
        XCTAssertEqual(next, 6)
        XCTAssertTrue(tracker.take(6, for: address, on: .gnosis))
        tracker.giveBack(5, for: address, on: .gnosis)
        next = try await tracker.next(for: address, on: .gnosis)
        XCTAssertEqual(next, 7)
    }

    func testSeparateAccountsDontShareCache() async throws {
        let tracker = tracker("0x5", "0x10")
        let a = try await tracker.next(for: "0xaa", on: .gnosis)
        let b = try await tracker.next(for: "0xbb", on: .gnosis)
        XCTAssertEqual(a, 5)
        XCTAssertEqual(b, 16)
    }

    func testCaseInsensitiveAddress() async throws {
        // 0xABCD and 0xabcd should hit the same cache entry — we lowercase
        // internally so the user's checksum casing doesn't fragment state.
        let tracker = tracker("0x5", "0x5")
        _ = try await tracker.next(for: "0xABCD", on: .gnosis)
        XCTAssertTrue(tracker.take(5, for: "0xABCD", on: .gnosis))
        let next = try await tracker.next(for: "0xabcd", on: .gnosis)
        XCTAssertEqual(next, 6, "mixed-case addresses should share cache")
    }
}
