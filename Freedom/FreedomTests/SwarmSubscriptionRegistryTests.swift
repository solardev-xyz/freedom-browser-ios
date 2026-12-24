import WebKit
import XCTest
@testable import Freedom

/// Registry semantics: pipeline sharing, per-origin cap, node-pool
/// error mapping, teardown scopes, and the SubscriptionMessage shape.
/// All async — the registry is `@MainActor` and its deinit must not
/// run from a synchronous XCTest method (see SwarmReadBudgetTests).
@MainActor
final class SwarmSubscriptionRegistryTests: XCTestCase {
    private final class Harness {
        var handles: [String: StubSubscriptionHandle] = [:]
        var dialCount = 0
        var historyDials = 0
        /// Applied to each new handle before it establishes.
        var configure: ((StubSubscriptionHandle) -> Void)?

        @MainActor
        func makeRegistry(cap: Int = 4) -> SwarmSubscriptionRegistry {
            SwarmSubscriptionRegistry(
                connect: { kind, key, history in
                    self.dialCount += 1
                    if history { self.historyDials += 1 }
                    let handle = StubSubscriptionHandle()
                    self.configure?(handle)
                    self.handles["\(kind):\(key)"] = handle
                    return handle
                },
                maxSubscriptionsPerOrigin: cap
            )
        }
    }

    private let owner = ObjectIdentifier(NSObject())
    private static let key = String(repeating: "ab", count: 32)

    func testSameKeySharesOnePipelineAndFansOut() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        var received: [String: [[String: Any]]] = [:]

        let first = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
            deliver: { received["first", default: []].append($0) }
        )
        let second = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
            deliver: { received["second", default: []].append($0) }
        )
        XCTAssertEqual(harness.dialCount, 1, "same (kind, key) must share a pipeline")
        XCTAssertNotEqual(first, second, "each subscription independently addressable")

        harness.handles["gsoc:\(Self.key)"]?.push(Data("hello".utf8))
        XCTAssertEqual(received["first"]?.count, 1)
        XCTAssertEqual(received["second"]?.count, 1)

        // SWIP SubscriptionMessage shape.
        let message = try XCTUnwrap(received["first"]?.first)
        XCTAssertEqual(message["type"] as? String, "swarm_subscription")
        XCTAssertEqual(message["subscription"] as? String, first)
        let result = try XCTUnwrap(message["result"] as? [String: Any])
        XCTAssertEqual(result["kind"] as? String, "gsoc")
        XCTAssertEqual(result["key"] as? String, Self.key)
        XCTAssertEqual(result["encoding"] as? String, "base64")
        XCTAssertEqual(result["data"] as? String, Data("hello".utf8).base64EncodedString())
        XCTAssertNotNil(result["receivedAt"] as? Int)
    }

    /// Leaving a page ends what it listens to, in WebKit's callback for the
    /// next page (as `BrowserTab` does).
    func testLeavingAPageEndsItsSubscriptions() async throws {
        final class Leaving: NSObject, WKNavigationDelegate {
            var committed: () -> Void = {}
            var finished: CheckedContinuation<Void, Never>?

            nonisolated deinit {}

            func webView(_: WKWebView, didCommit _: WKNavigation!) { committed() }
            func webView(_: WKWebView, didFinish _: WKNavigation!) { finished?.resume(); finished = nil }
        }

        let harness = Harness()
        let registry = harness.makeRegistry()
        for key in [Self.key, String(repeating: "cd", count: 32)] {
            _ = try await registry.subscribe(
                origin: "https://a.example", owner: owner, kind: "gsoc", key: key, deliver: { _ in }
            )
        }
        let leaving = Leaving()
        // The harness keeps its stand-ins, so the real socket goes by itself.
        var socket: SwarmSubscriptionSocket? = SwarmSubscriptionSocket(kind: "gsoc", key: Self.key)
        weak let released = socket
        leaving.committed = { [owner] in
            registry.cancelByOwner(owner)
            socket = nil
        }
        let view = WKWebView()
        view.navigationDelegate = leaving
        await withCheckedContinuation { finished in
            leaving.finished = finished
            view.loadHTMLString("<p>next</p>", baseURL: URL(string: "https://b.example"))
        }
        XCTAssertEqual(registry.activeCount(origin: "https://a.example"), 0)
        XCTAssertTrue(harness.handles.values.allSatisfy(\.cancelled))
        XCTAssertNil(released)
    }

    func testUnsubscribeIsOriginScopedAndReleasesLastPipeline() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        let id = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
            deliver: { _ in }
        )
        // Another origin can't close it.
        XCTAssertFalse(registry.unsubscribe(origin: "https://b.example", id: id))
        XCTAssertFalse(registry.unsubscribe(origin: "https://a.example", id: "nope"))
        XCTAssertTrue(registry.unsubscribe(origin: "https://a.example", id: id))
        XCTAssertTrue(
            try XCTUnwrap(harness.handles["gsoc:\(Self.key)"]).cancelled,
            "last subscriber gone → pipeline released"
        )
        // Idempotent-ish: second close reports not-found.
        XCTAssertFalse(registry.unsubscribe(origin: "https://a.example", id: id))
    }

    func testPerOriginCapCountsPerOrigin() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry(cap: 2)
        for i in 0..<2 {
            _ = try await registry.subscribe(
                origin: "https://a.example", owner: owner,
                kind: "gsoc", key: String(repeating: "0\(i)", count: 32),
                deliver: { _ in }
            )
        }
        do {
            _ = try await registry.subscribe(
                origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
                deliver: { _ in }
            )
            XCTFail("expected tooManySubscriptions")
        } catch SwarmSubscriptionRegistry.RegistryError.tooManySubscriptions(let limit) {
            XCTAssertEqual(limit, 2)
        }
        // A different origin still has budget.
        _ = try await registry.subscribe(
            origin: "https://b.example", owner: owner, kind: "gsoc", key: Self.key,
            deliver: { _ in }
        )
    }

    func testNodePoolExhaustionMapsDistinctlyAndFreesSlot() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        harness.handles["seed"] = StubSubscriptionHandle()  // unused; keeps map non-empty

        let limited = StubSubscriptionHandle()
        limited.establishError = .nodeSubscriptionLimit
        let registry2 = SwarmSubscriptionRegistry(
            connect: { _, _, _ in limited }, maxSubscriptionsPerOrigin: 4
        )
        do {
            _ = try await registry2.subscribe(
                origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
                deliver: { _ in }
            )
            XCTFail("expected nodeSubscriptionLimit")
        } catch SwarmSubscriptionRegistry.RegistryError.nodeSubscriptionLimit {
        }
        XCTAssertTrue(limited.cancelled, "failed dial must not leak the pipeline slot")
        XCTAssertEqual(registry2.activeCount(origin: "https://a.example"), 0)
        _ = registry  // silence unused warning
    }

    func testCancelByOwnerAndByOrigin() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry(cap: 8)
        let otherOwner = ObjectIdentifier(NSString())
        _ = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
            deliver: { _ in }
        )
        _ = try await registry.subscribe(
            origin: "https://a.example", owner: otherOwner,
            kind: "pss", key: String(repeating: "cd", count: 32),
            deliver: { _ in }
        )
        registry.cancelByOwner(owner)
        XCTAssertEqual(registry.activeCount(origin: "https://a.example"), 1)
        XCTAssertTrue(try XCTUnwrap(harness.handles["gsoc:\(Self.key)"]).cancelled)

        registry.cancelByOrigin("https://a.example")
        XCTAssertEqual(registry.activeCount(origin: "https://a.example"), 0)
    }

    func testRevocationNotificationTearsDownOrigin() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        _ = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key,
            deliver: { _ in }
        )
        NotificationCenter.default.post(
            name: .swarmPermissionRevoked, object: nil,
            userInfo: ["origin": "https://a.example"]
        )
        XCTAssertEqual(registry.activeCount(origin: "https://a.example"), 0)
        XCTAssertTrue(try XCTUnwrap(harness.handles["gsoc:\(Self.key)"]).cancelled)
    }

    // MARK: - Current SWIP messaging rules

    /// SWIP: a genuine repeat (a second "ok") must reach the page.
    func testIdenticalPayloadsAreAllDelivered() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        var count = 0
        _ = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "pss", key: Self.key,
            deliver: { _ in count += 1 }
        )
        let handle = try XCTUnwrap(harness.handles["pss:\(Self.key)"])
        handle.push(Data("ok".utf8))
        handle.push(Data("ok".utf8))
        handle.push(Data())
        handle.push(Data())
        XCTAssertEqual(count, 4)
    }

    /// A mailbox backlog arrives while the subscription is still being
    /// established: held and delivered before subscribe returns.
    func testMessagesArrivingWhileEstablishingAreHeldNotDropped() async throws {
        let harness = Harness()
        harness.configure = { $0.deliverWhileEstablishing = [Data("one".utf8), Data("two".utf8)] }
        let registry = harness.makeRegistry()
        var payloads: [String] = []
        let id = try await registry.subscribe(
            origin: "https://a.example", owner: owner, kind: "pss", key: Self.key, history: true,
            deliver: { message in
                let result = message["result"] as? [String: Any]
                payloads.append((result?["data"] as? String).flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) } ?? "?")
                XCTAssertNotNil(message["subscription"] as? String)
            }
        )
        XCTAssertEqual(payloads, ["one", "two"], "held, in order, before subscribe returned")
        XCTAssertFalse(id.isEmpty)
    }

    /// Ant sends the backlog only to the socket that asked for it.
    func testHistorySubscriptionsGetTheirOwnSocket() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        _ = try await registry.subscribe(origin: "https://a.example", owner: owner, kind: "pss", key: Self.key, deliver: { _ in })
        _ = try await registry.subscribe(origin: "https://a.example", owner: owner, kind: "pss", key: Self.key, deliver: { _ in })
        XCTAssertEqual(harness.dialCount, 1, "live subscriptions share a socket")
        _ = try await registry.subscribe(origin: "https://a.example", owner: owner, kind: "pss", key: Self.key, history: true, deliver: { _ in })
        XCTAssertEqual(harness.dialCount, 2)
        XCTAssertEqual(harness.historyDials, 1)
    }

    /// SWIP: subscriptions still being established count toward the cap.
    func testEstablishingSubscriptionsCountTowardTheCap() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry(cap: 1)
        var refused = false
        harness.configure = { handle in
            handle.whileEstablishing = { @MainActor in
                do {
                    _ = try await registry.subscribe(
                        origin: "https://a.example", owner: self.owner, kind: "gsoc",
                        key: String(repeating: "cd", count: 32), deliver: { _ in }
                    )
                } catch SwarmSubscriptionRegistry.RegistryError.tooManySubscriptions {
                    refused = true
                } catch {}
            }
        }
        _ = try await registry.subscribe(origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key, deliver: { _ in })
        XCTAssertTrue(refused)
    }

    /// Torn down (the page moved on) while establishing: cancelled, and the
    /// pipeline is released.
    func testATeardownWhileEstablishingCancelsTheSubscription() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        harness.configure = { handle in
            handle.whileEstablishing = { @MainActor in registry.cancelByOwner(self.owner) }
        }
        do {
            _ = try await registry.subscribe(origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key, deliver: { _ in })
            XCTFail("expected subscriptionCancelled")
        } catch {
            XCTAssertEqual(error as? SwarmSubscriptionRegistry.RegistryError, .subscriptionCancelled)
        }
        XCTAssertTrue(try XCTUnwrap(harness.handles["gsoc:\(Self.key)"]).cancelled)
        XCTAssertEqual(registry.activeCount(origin: "https://a.example"), 0)
    }

    /// Revoking only the messaging grant tears the origin's subscriptions down.
    func testRevokingMessagingTearsDownTheOrigin() async throws {
        let harness = Harness()
        let registry = harness.makeRegistry()
        _ = try await registry.subscribe(origin: "https://a.example", owner: owner, kind: "gsoc", key: Self.key, deliver: { _ in })
        NotificationCenter.default.post(name: .swarmMessagingRevoked, object: nil, userInfo: ["origin": "https://a.example"])
        XCTAssertEqual(registry.activeCount(origin: "https://a.example"), 0)
        XCTAssertTrue(try XCTUnwrap(harness.handles["gsoc:\(Self.key)"]).cancelled)
    }

    func testTheHistorySocketAsksAntForTheMailbox() {
        let key = String(repeating: "ab", count: 32)
        XCTAssertEqual(SwarmSubscriptionSocket.url(kind: "pss", key: key, history: true).absoluteString,
                       "ws://127.0.0.1:1633/pss/subscribe/\(key)?history=true")
        XCTAssertEqual(SwarmSubscriptionSocket.url(kind: "pss", key: key, history: false).absoluteString,
                       "ws://127.0.0.1:1633/pss/subscribe/\(key)")
        XCTAssertEqual(SwarmSubscriptionSocket.url(kind: "gsoc", key: key, history: true).absoluteString,
                       "ws://127.0.0.1:1633/gsoc/subscribe/\(key)", "a GSOC has no backlog")
    }

}
