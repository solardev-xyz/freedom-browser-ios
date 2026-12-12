import SwarmKit
import XCTest
@testable import Freedom

/// `SwarmNodePhase.of`: which node states a page's call waits for.
final class SwarmNodePhaseTests: XCTestCase {
    func testRunningIsReady() {
        XCTAssertEqual(SwarmNodePhase.of(status: .running, identitySwapping: false, enabled: true), .ready)
    }

    func testStartingOrNotYetStartedIsComingUp() {
        XCTAssertEqual(SwarmNodePhase.of(status: .starting, identitySwapping: false, enabled: true), .comingUp)
        XCTAssertEqual(SwarmNodePhase.of(status: .idle, identitySwapping: false, enabled: true), .comingUp)
    }

    /// An identity swap stops the node and starts it under the new key:
    /// the stop in between is not the user turning it off.
    func testAnIdentitySwapIsComingUpWhateverTheStatus() {
        for status in [SwarmStatus.stopping, .stopped, .starting, .running, .idle] {
            XCTAssertEqual(SwarmNodePhase.of(status: status, identitySwapping: true, enabled: true), .comingUp, "\(status)")
        }
    }

    func testOffDisabledOrFailedIsOff() {
        XCTAssertEqual(SwarmNodePhase.of(status: .idle, identitySwapping: false, enabled: false), .off)
        XCTAssertEqual(SwarmNodePhase.of(status: .stopped, identitySwapping: false, enabled: true), .off)
        XCTAssertEqual(SwarmNodePhase.of(status: .failed, identitySwapping: false, enabled: true), .off)
        XCTAssertEqual(SwarmNodePhase.of(status: .stopping, identitySwapping: false, enabled: true), .off)
    }
}
