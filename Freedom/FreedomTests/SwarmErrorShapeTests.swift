import XCTest
@testable import Freedom

/// SWIP §"Error Format" / §"Structured Error Reasons": the wire shape of
/// `window.swarm` errors.
@MainActor
final class SwarmErrorShapeTests: XCTestCase {
    private typealias Payload = SwarmRouter.ErrorPayload

    func testInvalidParamsWithoutAReasonSaysInvalidParams() {
        let wire = Payload(code: Payload.Code.invalidParams, message: "bad", dataReason: nil).wireObject
        XCTAssertEqual((wire["data"] as? [String: Any])?["reason"] as? String, "invalid_params")
    }

    /// A 4900 without a reason means "provider off, or a manifest the origin
    /// depends on could not be read": no `data` at all.
    func testANodeErrorWithoutAReasonHasNoData() {
        let wire = Payload(code: Payload.Code.nodeUnavailable, message: "manifest", dataReason: nil).wireObject
        XCTAssertNil(wire["data"])
        XCTAssertEqual(wire["code"] as? Int, 4900)
    }

    func testDetailsSitBesideTheReason() {
        let wire = Payload(
            code: Payload.Code.invalidParams, message: "big",
            dataReason: Payload.Reason.payloadTooLarge, details: .limit(10, actual: 11)
        ).wireObject
        let data = wire["data"] as? [String: Any]
        XCTAssertEqual(data?["reason"] as? String, "payload_too_large")
        XCTAssertEqual(data?["limit"] as? Int, 10)
        XCTAssertEqual(data?["actual"] as? Int, 11)
    }

    func testAnUnsupportedOptionIsNamed() throws {
        do {
            try SwarmRouter.requireEmptyOptions(["options": ["zeta": 1, "alpha": true]])
            XCTFail("expected a refusal")
        } catch SwarmRouter.RouterError.invalidParams(let reason, _, let details) {
            XCTAssertEqual(reason, "unsupported_option")
            XCTAssertEqual(details, .option("alpha"))
        }
    }

    func testRateLimitedCarriesTheBudget() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let budget = SwarmReadBudget(now: { clock })
        for _ in 0..<SwarmReadBudget.Limits.anonymous.maxRequests {
            XCTAssertTrue(budget.admit(origin: "https://a.example", isConnected: false))
        }
        XCTAssertFalse(budget.admit(origin: "https://a.example", isConnected: false))
        clock = clock.addingTimeInterval(15)
        let details = budget.refusalDetails(origin: "https://a.example", isConnected: false).values
        XCTAssertEqual(details["windowMs"], .int(60_000))
        XCTAssertEqual(details["maxRequests"], .int(120))
        XCTAssertEqual(details["maxBytes"], .int(512 * 1024))
        XCTAssertEqual(details["retryAfterMs"], .int(45_000))
    }

    func testFeedNamesAreMeasuredInUTF16CodeUnits() {
        let family = "👨‍👩‍👧‍👦"  // one grapheme, 11 UTF-16 code units
        XCTAssertEqual(family.count, 1)
        XCTAssertTrue(SwarmRouter.isValidFeedName(String(repeating: "a", count: 64)))
        XCTAssertFalse(SwarmRouter.isValidFeedName(String(repeating: "a", count: 65)))
        XCTAssertTrue(SwarmRouter.isValidFeedName(String(repeating: family, count: 5)))   // 55 units
        XCTAssertFalse(SwarmRouter.isValidFeedName(String(repeating: family, count: 6)))  // 66 units
    }
}
