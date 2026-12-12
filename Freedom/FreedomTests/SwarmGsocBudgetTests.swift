import XCTest
@testable import Freedom

/// SWIP messaging §"Limits": an origin may start a bounded number of new
/// GSOC topics (each a mining search) per window; topics already derived
/// don't count, and concurrent requests for one topic share the work.
@MainActor
final class SwarmGsocBudgetTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_000)

    private func service() -> SwarmMessagingService {
        SwarmMessagingService(
            sendPss: { _, _, _, _, _ in },
            getAddresses: { ("", "") },
            chunkService: SwarmChunkService.live(bee: BeeAPIClient()),
            now: { [unowned self] in clock }
        )
    }

    func testTheSeventeenthNewTopicInAMinuteIsRateLimited() async throws {
        let messaging = service()
        for i in 0..<SwarmMessagingService.newTopicsPerWindow {
            _ = try await messaging.gsocDerivation(topic: "topic \(i)", origin: "https://a.example")
        }
        // Already derived: free.
        _ = try await messaging.gsocDerivation(topic: "topic 0", origin: "https://a.example")
        do {
            _ = try await messaging.gsocDerivation(topic: "one more", origin: "https://a.example")
            XCTFail("expected the new-topic limit")
        } catch SwarmMessagingService.MessagingError.newTopicRateLimited(let retryAfterMs) {
            XCTAssertGreaterThan(retryAfterMs, 0)
            XCTAssertLessThanOrEqual(retryAfterMs, 60_000)
        }
        // Another origin has its own budget; the window rolls over.
        _ = try await messaging.gsocDerivation(topic: "b's topic", origin: "https://b.example")
        clock = clock.addingTimeInterval(61)
        _ = try await messaging.gsocDerivation(topic: "one more", origin: "https://a.example")
    }

    func testConcurrentRequestsForOneTopicShareTheDerivation() async throws {
        let messaging = service()
        async let first = messaging.gsocDerivation(topic: "shared", origin: "https://a.example")
        async let second = messaging.gsocDerivation(topic: "shared", origin: "https://a.example")
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.addressHex, b.addressHex)
    }
}
