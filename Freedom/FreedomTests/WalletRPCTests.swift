import XCTest
@testable import Freedom

/// The wallet's own reads: what they ask for, and what becomes of the answer.
/// Which source answers is `CoreChainTests`'.
@MainActor
final class WalletRPCTests: XCTestCase {
    private var stack: ChainStackBundle!

    override func setUp() async throws { stack = try ChainStackBundle() }

    private var asked: [ChainAsk] { stack.chains.asked }

    func testWhatTheWalletAsksFor() async throws {
        stack.chains.answers = [
            "eth_getBalance": ["0x8ac7230489e80000"], "eth_call": ["0x01"], "eth_getTransactionCount": ["0x5"],
            "eth_estimateGas": ["0x5208"],
        ]
        let rpc = stack.rpc
        let balance = try await rpc.balance(of: "0xabc", on: .gnosis)
        XCTAssertEqual(balance, "0x8ac7230489e80000")
        let result = try await rpc.call("0xdef", "0x70a08231", on: .mainnet)
        XCTAssertEqual(result, "0x01")
        let count = try await rpc.transactionCount(of: "0xabc", on: .gnosis)
        XCTAssertEqual(count, "0x5")
        let gas = try await rpc.estimateGas(from: "0xabc", to: "0xdef", valueHex: "0x1", dataHex: "0x", on: .gnosis)
        XCTAssertEqual(gas, "0x5208")
        // No page asks: a slow source keeps its time.
        XCTAssertEqual(asked, [
            ChainAsk(chainID: 100, method: "eth_getBalance", params: ["0xabc", "latest"]),
            ChainAsk(chainID: 1, method: "eth_call", params: [["to": "0xdef", "data": "0x70a08231"], "latest"]),
            ChainAsk(chainID: 100, method: "eth_getTransactionCount", params: ["0xabc", "pending"]),
            ChainAsk(
                chainID: 100, method: "eth_estimateGas",
                params: [["from": "0xabc", "to": "0xdef", "value": "0x1", "data": "0x"]]
            ),
        ])
    }

    func testAReceiptComesWithItsBlock() async throws {
        let receipt: JSONValue = ["transactionHash": "0xAA", "status": "0x1", "blockNumber": "0x2a", "logs": []]
        stack.chains.answers["eth_getTransactionReceipt"] = [.null, receipt]
        let pending = try await stack.rpc.getTransactionReceipt(hash: "0xaa", on: .gnosis)
        XCTAssertNil(pending)
        let mined = try await stack.rpc.getTransactionReceipt(hash: "0xaa", on: .gnosis)
        XCTAssertEqual(mined?.blockNumber, "0x2a")
        XCTAssertEqual(mined?.hasSucceeded, true)
    }

    func testAnotherOnesReceipt() async throws {
        for receipt: JSONValue in [
            ["transactionHash": "0xbb", "status": "0x1", "blockNumber": "0x2a"], ["status": "0x1", "blockNumber": "0x2a"],
        ] {
            stack.chains.answers["eth_getTransactionReceipt"] = [receipt]
            do {
                let receipt = try await stack.rpc.getTransactionReceipt(hash: "0xaa", on: .gnosis)
                XCTFail("read \(String(describing: receipt))")
            } catch { XCTAssertEqual(error as? ChainFailure, .unreadable) }
        }
    }

    func testAnAnswerOfAnotherKindIsNone() async throws {
        stack.chains.answers["eth_getBalance"] = [.null, ["0x1"]]
        for _ in 0..<2 {
            do {
                let balance = try await stack.rpc.balance(of: "0xabc", on: .gnosis)
                XCTFail("read \(balance)")
            } catch { XCTAssertEqual(error as? ChainFailure, .unreadable) }
        }
    }

    func testWhatTheUserIsTold() {
        XCTAssertEqual(ChainFailure(message: "nonce too low", code: -32000).localizedDescription, "nonce too low")
        XCTAssertTrue(ChainFailure(message: "e1f3 failed").localizedDescription.hasPrefix("The network couldn't answer."))
        XCTAssertTrue(
            ChainFailure(message: "e1f3 failed", isTimeout: true).localizedDescription.hasPrefix("The network took too long")
        )
        XCTAssertTrue(ChainFailure(message: "err: Insufficient funds for gas * price", code: -32000).isInsufficientFunds)
        XCTAssertFalse(ChainFailure(message: "nonce too low", code: -32000).isInsufficientFunds)
    }
}
