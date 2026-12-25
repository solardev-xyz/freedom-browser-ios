import BigInt
import XCTest
import web3
@testable import Freedom

/// The wallet's balance cache: last known balances show at once, the
/// refresh is silent, a failed refresh keeps the cache, a new holder
/// starts fresh. Plus what is said about a recipient's name.
@MainActor
final class WalletBalanceStoreTests: XCTestCase {
    private var answers: [Int: [Token: BigUInt]] = [:]
    private var calls = 0
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var keep: [AnyObject] = []
    private let holder = "0x1111111111111111111111111111111111111111"
    private let other = "0x2222222222222222222222222222222222222222"

    private func store() -> WalletBalanceStore {
        let s = WalletBalanceStore(fetch: { [unowned self] _, chain, _ in
            calls += 1
            return answers[chain.id] ?? [:]
        }, now: { [unowned self] in now })
        keep.append(s)
        return s
    }

    private var native: Token { TokenRegistry.native(for: .gnosis) }

    func testRefreshCachesAndReusesWithinTheInterval() async {
        answers[100] = [native: 5]
        let s = store()
        XCTAssertNil(s.balances(on: .gnosis))
        let first = await s.refresh(holder: holder, chain: .gnosis)
        XCTAssertEqual(first?[native], 5)
        XCTAssertEqual(s.balance(of: native, on: .gnosis), 5)
        XCTAssertEqual(calls, 1)
        // A screen re-appearing seconds later does not refetch.
        now = now.addingTimeInterval(5)
        _ = await s.refresh(holder: holder, chain: .gnosis)
        XCTAssertEqual(calls, 1)
        // A forced refresh, or a stale snapshot, does.
        _ = await s.refresh(holder: holder, chain: .gnosis, minInterval: 0)
        XCTAssertEqual(calls, 2)
        now = now.addingTimeInterval(WalletBalanceStore.defaultMinInterval + 1)
        _ = await s.refresh(holder: holder, chain: .gnosis)
        XCTAssertEqual(calls, 3)
    }

    func testFailedRefreshKeepsTheSnapshot() async {
        answers[100] = [native: 5]
        let s = store()
        _ = await s.refresh(holder: holder, chain: .gnosis)
        answers[100] = [:]
        let result = await s.refresh(holder: holder, chain: .gnosis, minInterval: 0)
        XCTAssertEqual(result?[native], 5, "every call failed: the last known balances stay")
        XCTAssertEqual(s.balance(of: native, on: .gnosis), 5)
        XCTAssertFalse(s.isRefreshing(.gnosis))
    }

    func testNewHolderClearsEverything() async {
        answers[100] = [native: 5]
        let s = store()
        _ = await s.refresh(holder: holder, chain: .gnosis)
        answers[100] = [native: 9]
        let result = await s.refresh(holder: other, chain: .gnosis)
        XCTAssertEqual(result?[native], 9)
        XCTAssertEqual(s.holder, other)
        XCTAssertEqual(calls, 2)
    }

    /// What the send screen says about the address a name led to.
    func testTheNoteOnARecipient() {
        func note(_ level: ENSTrustLevel, isFallback: Bool) -> String? {
            SendFlowView.note(
                on: ResolvedAddress(
                    address: EthereumAddress(holder), isEthereumFallback: isFallback,
                    trust: ENSTrust(
                        level: level, method: .direct, block: nil, agreed: [], dissented: [], queried: [], k: 1, m: 1
                    )
                ),
                chain: .gnosis
            )
        }
        let fallback = "No Gnosis Chain address on this name — using its Ethereum address."
        let unsure = "Only one server answered for this name. Check the address before you send."
        XCTAssertNil(note(.verified, isFallback: false))
        XCTAssertNil(note(.userConfigured, isFallback: false))
        XCTAssertEqual(note(.verified, isFallback: true), fallback)
        XCTAssertEqual(note(.unverified, isFallback: false), unsure)
        XCTAssertEqual(note(.unverified, isFallback: true), "\(fallback) \(unsure)")
    }
}
