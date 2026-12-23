import BigInt
import XCTest
@testable import Freedom

/// The gas-pricing hardening (freedom-browser-ios#1): a floor above the base
/// fee under a lowball quote, and errors instead of a price of zero.
@MainActor
final class GasOracleTests: XCTestCase {
    private let chains = FakeChains()
    private let gwei = BigUInt(1_000_000_000)

    private func price(_ quote: BigUInt, baseFee: BigUInt?) async throws -> BigUInt {
        chains.fee = .success(ChainFees(gasPrice: quote, baseFee: baseFee))
        return try await GasOracle(chains: chains).suggestedGasPrice(on: .gnosis)
    }

    func testLowballQuoteIsFlooredToBaseFeeWithHeadroom() async throws {
        // What happened in the field: a quote of 1 gwei while the base fee is
        // 2, which can never be mined.
        let floored = try await price(gwei, baseFee: gwei * 2)
        XCTAssertEqual(floored, gwei * 25 / 10 + gwei, "2 gwei × 1.25 + 1 gwei tip")
        let fromZero = try await price(0, baseFee: gwei)
        XCTAssertEqual(fromZero, gwei * 125 / 100 + gwei)
    }

    func testHealthyQuoteAboveFloorPassesThrough() async throws {
        let price = try await price(gwei * 5, baseFee: gwei)
        XCTAssertEqual(price, gwei * 5)
    }

    func testMissingBaseFeePassesQuoteThrough() async throws {
        let price = try await price(gwei * 2, baseFee: nil)
        XCTAssertEqual(price, gwei * 2)
    }

    func testNoPriceIsNeverAPriceOfZero() async throws {
        do {
            _ = try await price(0, baseFee: nil)
            XCTFail("expected zeroQuote")
        } catch GasOracle.Error.zeroQuote {}
        chains.fee = .failure(.unreadable)
        do {
            _ = try await GasOracle(chains: chains).suggestedGasPrice(on: .gnosis)
            XCTFail("expected the failure")
        } catch { XCTAssertEqual(error as? ChainFailure, .unreadable) }
    }
}
