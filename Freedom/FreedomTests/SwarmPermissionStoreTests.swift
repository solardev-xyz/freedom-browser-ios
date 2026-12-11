import SwiftData
import XCTest
@testable import Freedom

@MainActor
final class SwarmPermissionStoreTests: XCTestCase {
    private var container: ModelContainer!
    private var store: SwarmPermissionStore!

    override func setUp() async throws {
        container = try inMemoryContainer(for: SwarmPermission.self)
        store = SwarmPermissionStore(context: container.mainContext)
    }

    func testGrantThenIsConnected() {
        XCTAssertFalse(store.isConnected("foo.eth"))
        store.grant(origin: "foo.eth")
        XCTAssertTrue(store.isConnected("foo.eth"))
    }

    func testConnectedAtFollowsTheConnection() {
        XCTAssertNil(store.connectedAt("foo.eth"))
        store.grant(origin: "foo.eth")
        let since = try? XCTUnwrap(store.connectedAt("foo.eth"))
        XCTAssertNotNil(since)
        XCTAssertLessThanOrEqual(abs(since?.timeIntervalSinceNow ?? 99), 5)
        store.revoke(origin: "foo.eth")
        XCTAssertNil(store.connectedAt("foo.eth"))
    }

    func testGrantTwiceIsIdempotent() {
        store.grant(origin: "foo.eth")
        store.grant(origin: "foo.eth")
        XCTAssertTrue(store.isConnected("foo.eth"))
        // No duplicate row — the unique constraint would have thrown on save.
        let descriptor = FetchDescriptor<SwarmPermission>()
        let rows = (try? container.mainContext.fetch(descriptor)) ?? []
        XCTAssertEqual(rows.count, 1)
    }

    func testRevokeDropsGrantAndPostsNotification() {
        store.grant(origin: "foo.eth")
        let exp = expectation(forNotification: .swarmPermissionRevoked, object: nil) { n in
            (n.userInfo?["origin"] as? String) == "foo.eth"
        }
        store.revoke(origin: "foo.eth")
        wait(for: [exp], timeout: 1.0)
        XCTAssertFalse(store.isConnected("foo.eth"))
    }

    func testRevokeOfUnknownOriginIsNoOp() {
        let exp = expectation(forNotification: .swarmPermissionRevoked, object: nil)
        exp.isInverted = true
        store.revoke(origin: "unknown.eth")
        wait(for: [exp], timeout: 0.2)
    }

    func testTouchLastUsedAdvancesTimestamp() async throws {
        store.grant(origin: "foo.eth")
        let descriptor = FetchDescriptor<SwarmPermission>(
            predicate: #Predicate { $0.origin == "foo.eth" }
        )
        let initial = try XCTUnwrap(container.mainContext.fetch(descriptor).first?.lastUsedAt)
        try await Task.sleep(nanoseconds: 10_000_000)  // 10ms — coarse enough for `Date.now`
        store.touchLastUsed(origin: "foo.eth")
        let updated = try XCTUnwrap(container.mainContext.fetch(descriptor).first?.lastUsedAt)
        XCTAssertGreaterThan(updated, initial)
    }

    // MARK: - autoApproveFeeds (WP6.1)

    func testAutoApproveFeedsDefaultsToFalse() {
        store.grant(origin: "foo.eth")
        XCTAssertFalse(store.isAutoApproveFeeds(origin: "foo.eth"))
    }

    func testSetAutoApproveFeedsRoundtrip() {
        store.grant(origin: "foo.eth")
        store.setAutoApproveFeeds(origin: "foo.eth", enabled: true)
        XCTAssertTrue(store.isAutoApproveFeeds(origin: "foo.eth"))
        store.setAutoApproveFeeds(origin: "foo.eth", enabled: false)
        XCTAssertFalse(store.isAutoApproveFeeds(origin: "foo.eth"))
    }

    func testSetAutoApproveFeedsOnUnknownOriginIsNoOp() {
        // No grant exists — must not crash, must not create a stub row.
        store.setAutoApproveFeeds(origin: "ghost.eth", enabled: true)
        XCTAssertFalse(store.isAutoApproveFeeds(origin: "ghost.eth"))
    }

    func testAutoApproveFlagsAreIndependent() {
        store.grant(origin: "foo.eth")
        store.setAutoApprovePublish(origin: "foo.eth", enabled: true)
        XCTAssertTrue(store.isAutoApprovePublish(origin: "foo.eth"))
        XCTAssertFalse(store.isAutoApproveFeeds(origin: "foo.eth"))
    }

    // MARK: - feed grant and signing tier

    func testFeedGrantNeedsAConnectionAndDiesWithIt() {
        store.grantFeeds(origin: "foo.eth")
        XCTAssertFalse(store.hasFeedGrant("foo.eth"), "no connection row: no grant")
        store.grant(origin: "foo.eth")
        store.grantFeeds(origin: "foo.eth")
        store.setAutoApproveSigning(origin: "foo.eth", enabled: true)
        XCTAssertTrue(store.hasFeedGrant("foo.eth"))
        store.revoke(origin: "foo.eth")
        store.grant(origin: "foo.eth")
        XCTAssertFalse(store.hasFeedGrant("foo.eth"), "SWIP: disconnect revokes every tier grant")
        XCTAssertFalse(store.isAutoApproveSigning(origin: "foo.eth"))
    }

    func testSigningAutoApproveIsIndependentOfFeeds() {
        store.grant(origin: "foo.eth")
        store.setAutoApproveFeeds(origin: "foo.eth", enabled: true)
        XCTAssertFalse(store.isAutoApproveSigning(origin: "foo.eth"))
        store.setAutoApproveSigning(origin: "foo.eth", enabled: true)
        store.setAutoApproveFeeds(origin: "foo.eth", enabled: false)
        XCTAssertTrue(store.isAutoApproveSigning(origin: "foo.eth"))
    }

    /// Before the split, a connected origin with an identity held the feed
    /// grant, and auto-approved signing whenever it auto-approved feeds.
    func testTheSplitMigrationKeepsWhatOriginsHad() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "split-\(UUID().uuidString)"))
        store.grant(origin: "withidentity.eth")
        store.setAutoApproveFeeds(origin: "withidentity.eth", enabled: true)
        store.grant(origin: "noidentity.eth")

        XCTAssertTrue(store.migrateToSplitFeedTiers(hasIdentity: { $0 == "withidentity.eth" }, defaults: defaults))
        XCTAssertTrue(store.hasFeedGrant("withidentity.eth"))
        XCTAssertTrue(store.isAutoApproveSigning(origin: "withidentity.eth"))
        XCTAssertFalse(store.hasFeedGrant("noidentity.eth"))
        XCTAssertFalse(store.isAutoApproveSigning(origin: "noidentity.eth"))

        // Once only: a later revoke + reconnect isn't re-granted.
        store.revoke(origin: "withidentity.eth")
        store.grant(origin: "withidentity.eth")
        XCTAssertFalse(store.migrateToSplitFeedTiers(hasIdentity: { _ in true }, defaults: defaults))
        XCTAssertFalse(store.hasFeedGrant("withidentity.eth"))
    }

    func testConnectedOriginKeysFollowGrantsAndRevokes() {
        store.grant(origin: "b.eth")
        store.grant(origin: "a.eth")
        XCTAssertEqual(store.connectedOriginKeys, ["a.eth", "b.eth"])
        store.revoke(origin: "a.eth")
        XCTAssertEqual(store.connectedOriginKeys, ["b.eth"])
    }

    // MARK: - messaging tier (SWIP messaging extension)

    func testMessagingGrantLifecycle() {
        XCTAssertFalse(store.hasMessagingGrant("foo.eth"))
        // No connection row → grant is a no-op (messaging requires
        // the base connection first).
        store.grantMessaging(origin: "foo.eth")
        XCTAssertFalse(store.hasMessagingGrant("foo.eth"))

        store.grant(origin: "foo.eth")
        store.grantMessaging(origin: "foo.eth")
        XCTAssertTrue(store.hasMessagingGrant("foo.eth"))
    }

    func testRevokeDropsMessagingGrantAndAutoApprove() {
        store.grant(origin: "foo.eth")
        store.grantMessaging(origin: "foo.eth")
        store.setAutoApproveMessaging(origin: "foo.eth", enabled: true)
        store.revoke(origin: "foo.eth")
        // Re-grant starts fresh — SWIP: revocation kills the tier.
        store.grant(origin: "foo.eth")
        XCTAssertFalse(store.hasMessagingGrant("foo.eth"))
        XCTAssertFalse(store.isAutoApproveMessaging(origin: "foo.eth"))
    }

    func testAutoApproveMessagingRoundtrip() {
        store.grant(origin: "foo.eth")
        XCTAssertFalse(store.isAutoApproveMessaging(origin: "foo.eth"))
        store.setAutoApproveMessaging(origin: "foo.eth", enabled: true)
        XCTAssertTrue(store.isAutoApproveMessaging(origin: "foo.eth"))
        XCTAssertFalse(store.isAutoApproveFeeds(origin: "foo.eth"),
                       "messaging flag independent of feeds")
    }
}
