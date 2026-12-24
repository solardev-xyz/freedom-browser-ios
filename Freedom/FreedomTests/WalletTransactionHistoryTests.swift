import BigInt
import SwiftData
import XCTest
import web3
@testable import Freedom

/// The wallet's transaction ledger — desktop payment-history parity for
/// the kinds iOS signs: pending on broadcast, confirmed / failed from
/// the receipt, re-polled once at launch.
@MainActor
final class WalletTransactionHistoryTests: XCTestCase {
    private var container: ModelContainer!
    private var store: WalletTransactionHistoryStore!
    private var keep: [AnyObject] = []

    override func setUp() async throws {
        container = try inMemoryContainer(for: WalletTransactionRecord.self)
        store = WalletTransactionHistoryStore(context: container.mainContext)
        keep.append(store)
    }

    private let sender = "0x1111111111111111111111111111111111111111"
    private let recipient = EthereumAddress("0x2222222222222222222222222222222222222222")

    private func native(_ amount: BigUInt = 5, origin: String? = nil, kind: WalletTransactionKind = .walletSend) -> WalletTransactionContext {
        WalletTransactionContext(kind: kind, toAddress: recipient.asString(), assetAddress: nil, assetSymbol: "xDAI", assetDecimals: 18, amount: amount, origin: origin)
    }

    private func receipt(status: String, gasUsed: String = "0x5208", price: String = "0x3b9aca00") -> WalletRPC.TransactionReceipt {
        WalletRPC.TransactionReceipt(
            transactionHash: "0xaa", status: status, blockNumber: "0x10", gasUsed: gasUsed, effectiveGasPrice: price
        )
    }

    func testRecordIsPendingAndNewestFirst() {
        let first = store.record(txHash: "0xaa", chainID: 100, from: sender, context: native())
        let second = store.record(txHash: "0xbb", chainID: 1, from: sender, context: native(7, origin: "https://app.example", kind: .dappSend))
        XCTAssertEqual(store.entries.map(\.txHash), ["0xbb", "0xaa"])
        XCTAssertEqual(first.status, .pending)
        XCTAssertEqual(store.pendingCount, 2)
        XCTAssertEqual(second.origin, "https://app.example")
        XCTAssertEqual(second.amountValue, 7)
        XCTAssertEqual(second.token.symbol, "xDAI")
    }

    /// It is there before it is sent, and says so if nobody knows more.
    func testAnEntryBeforeItIsSent() throws {
        let entry = store.begin(txHash: "0xaa", chainID: 100, from: sender, context: native())
        XCTAssertFalse(store.hasUncertain(from: sender, chainID: 100), "it is on its way")
        // The app ended here.
        let later = WalletTransactionHistoryStore(context: container.mainContext)
        keep.append(later)
        XCTAssertTrue(later.hasUncertain(from: sender.uppercased(), chainID: 100))
        XCTAssertFalse(later.hasUncertain(from: sender, chainID: 1))
        XCTAssertFalse(later.hasUncertain(from: recipient.asString(), chainID: 100))

        XCTAssertNotNil(store.end(entry, wasSent: .maybe))
        XCTAssertTrue(store.hasUncertain(from: sender, chainID: 100))
        // The same transaction once more.
        let again = store.begin(txHash: "0xaa", chainID: 100, from: sender, context: native())
        XCTAssertNil(store.end(again, wasSent: .no))
        XCTAssertTrue(store.hasUncertain(from: sender, chainID: 100), "the first may still be out")
        XCTAssertEqual(store.entries.count, 1)
        let row = try XCTUnwrap(store.end(store.begin(txHash: "0xaa", chainID: 100, from: sender, context: native()), wasSent: .yes))
        XCTAssertFalse(store.hasUncertain(from: sender, chainID: 100))
        XCTAssertEqual(row.status, .pending)

        let refused = store.begin(txHash: "0xbb", chainID: 100, from: sender, context: native())
        XCTAssertNil(store.end(refused, wasSent: .no))
        let mined = try XCTUnwrap(store.end(store.begin(txHash: "0xcc", chainID: 100, from: sender, context: native()), wasSent: .maybe))
        XCTAssertTrue(store.apply(receipt(status: "0x1"), to: mined))
        XCTAssertFalse(store.hasUncertain(from: sender, chainID: 100))
        XCTAssertEqual(store.entries.map(\.txHash), ["0xcc", "0xaa"])

        let cleared = store.begin(txHash: "0xdd", chainID: 100, from: sender, context: native())
        store.clearAll()
        XCTAssertNil(store.end(cleared, wasSent: .yes))
        XCTAssertEqual(store.entries.count, 0)
    }

    func testReceiptDrivesTheFinalStatus() {
        let ok = store.record(txHash: "0xaa", chainID: 100, from: sender, context: native())
        XCTAssertTrue(store.apply(receipt(status: "0x1"), to: ok))
        XCTAssertEqual(ok.status, .confirmed)
        XCTAssertNotNil(ok.confirmedAt)
        XCTAssertEqual(ok.gasUsed, "0x5208")
        XCTAssertEqual(ok.gasPrice, "0x3b9aca00")

        let reverted = store.record(txHash: "0xbb", chainID: 100, from: sender, context: native())
        XCTAssertTrue(store.apply(receipt(status: "0x0"), to: reverted))
        XCTAssertEqual(reverted.status, .failed)
        XCTAssertEqual(reverted.failureReason, "Reverted on chain")

        let mempool = store.record(txHash: "0xcc", chainID: 100, from: sender, context: native())
        XCTAssertFalse(store.apply(nil, to: mempool))
        XCTAssertEqual(mempool.status, .pending)
        // A final row never flips back.
        XCTAssertFalse(store.apply(receipt(status: "0x0"), to: ok))
        XCTAssertEqual(ok.status, .confirmed)
        XCTAssertEqual(store.pendingCount, 1)
    }

    func testRepollResolvesWhatItCanAndKeepsTheRest() async {
        store.record(txHash: "0xaa", chainID: 100, from: sender, context: native())
        store.record(txHash: "0xbb", chainID: 100, from: sender, context: native())
        store.record(txHash: "0xcc", chainID: 1, from: sender, context: native())
        struct Down: Error {}
        let outcome = await store.repollPending { hash, _ in
            switch hash {
            case "0xaa": return self.receipt(status: "0x1")
            case "0xbb": return nil
            default: throw Down()
            }
        }
        XCTAssertEqual(outcome.resolved, 1)
        XCTAssertEqual(outcome.stillPending, 2)
        XCTAssertEqual(store.entry(id: store.entries.first { $0.txHash == "0xaa" }!.id)?.status, .confirmed)
    }

    func testTrackFollowsTheReceipt() async throws {
        let row = store.record(txHash: "0xaa", chainID: 100, from: sender, context: native())
        var calls = 0
        store.track(row, pollInterval: .milliseconds(10)) { _, _ in
            calls += 1
            return calls < 3 ? nil : self.receipt(status: "0x1")
        }
        for _ in 0..<50 where row.status == .pending { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(row.status, .confirmed)
        XCTAssertEqual(calls, 3)
    }

    func testDappSendIsDescribedAsTheTransferTheUserSees() throws {
        let chain = Chain.gnosis
        let token = TokenRegistry.tokens(for: chain).first { !$0.isNative }!
        let calldata = try ERC20Coder.encodeTransfer(to: recipient, amount: 1_500)
        let transfer = WalletTransactionContext.describing(
            kind: .dappSend, to: token.address!, valueWei: 0, data: calldata,
            chain: chain, tokens: TokenRegistry.tokens(for: chain), origin: "https://app.example"
        )
        XCTAssertEqual(transfer.toAddress.lowercased(), recipient.asString().lowercased())
        XCTAssertEqual(transfer.assetSymbol, token.symbol)
        XCTAssertEqual(transfer.assetDecimals, token.decimals)
        XCTAssertEqual(transfer.amount, 1_500)
        XCTAssertEqual(transfer.assetAddress?.lowercased(), token.address?.asString().lowercased())

        let plain = WalletTransactionContext.describing(
            kind: .dappSend, to: recipient, valueWei: 9, data: Data([0x01, 0x02]),
            chain: chain, tokens: [], origin: nil
        )
        XCTAssertEqual(plain.assetSymbol, "xDAI")
        XCTAssertNil(plain.assetAddress)
        XCTAssertEqual(plain.amount, 9)
        XCTAssertNil(ERC20Coder.decodeTransfer(data: Data([0xa9, 0x05, 0x9c, 0xbb])))
    }

    func testReceiptDecodesFromRPCShape() throws {
        let json = #"{"status":"0x1","blockNumber":"0x2a","gasUsed":"0x5208","effectiveGasPrice":"0x1","logs":[]}"#
        let receipt = try JSONDecoder().decode(WalletRPC.TransactionReceipt.self, from: Data(json.utf8))
        XCTAssertEqual(receipt.hasSucceeded, true)
        XCTAssertEqual(receipt.blockNumber, "0x2a")
    }

    /// Only a receipt that says so ends a transaction.
    func testAReceiptThatDoesNotSayHowItEnded() throws {
        let row = store.record(txHash: "0xaa", chainID: 100, from: sender, context: native(1))
        for json in [#"{"blockNumber":"0x1"}"#, #"{"blockNumber":"0x1","status":"0x"}"#, #"{"blockNumber":"0x1","status":"0x2"}"#,
                     #"{"blockNumber":"-1","status":"0x1"}"#, #"{"blockNumber":"0x-1","status":"0x1"}"#,
                     #"{"status":"0x0"}"#, #"{"blockNumber":null,"status":"0x1"}"#] {
            let receipt = try JSONDecoder().decode(WalletRPC.TransactionReceipt.self, from: Data(json.utf8))
            XCTAssertNil(receipt.hasSucceeded, json)
            XCTAssertFalse(store.apply(receipt, to: row), json)
            XCTAssertEqual(row.status, .pending)
        }
        let reverted = try JSONDecoder().decode(
            WalletRPC.TransactionReceipt.self, from: Data(#"{"blockNumber":"0x1","status":"0x0"}"#.utf8)
        )
        XCTAssertTrue(store.apply(reverted, to: row))
        XCTAssertEqual(row.status, .failed)
    }

    func testFormatting() {
        let row = store.record(txHash: "0xaa", chainID: 100, from: sender, context: native(BigUInt(10).power(18), origin: "https://app.example", kind: .dappSend))
        XCTAssertEqual(WalletActivityFormatting.title(row), "Sent 1 xDAI")
        XCTAssertTrue(WalletActivityFormatting.subtitle(row, chain: .gnosis).hasPrefix("https://app.example · Gnosis Chain"))
        XCTAssertEqual(WalletActivityFormatting.abbreviated(recipient.asString()), "0x2222…2222")
        store.markConfirmed(row, receipt: receipt(status: "0x1", gasUsed: "0x5208", price: "0x3b9aca00"))
        XCTAssertEqual(WalletActivityFormatting.fee(row, chain: .gnosis), BalanceFormatter.format(wei: BigUInt(21_000) * BigUInt(1_000_000_000), on: .gnosis))
        let call = store.record(txHash: "0xbb", chainID: 100, from: sender, context: native(0, kind: .dappSend))
        XCTAssertEqual(WalletActivityFormatting.title(call), "Contract call")
    }
}
