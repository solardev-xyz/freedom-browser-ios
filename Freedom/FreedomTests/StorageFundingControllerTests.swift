import XCTest
@testable import Freedom

/// The node-side funding state machine: quote, wait for xDAI, buy once.
@MainActor
final class StorageFundingControllerTests: XCTestCase {
    private var keep: [AnyObject] = []
    private var sufficient = false
    private var quoteCalls = 0
    private var buys: [(depth: UInt8, amount: String, immutable: Bool, cap: String)] = []
    private var topups: [(amount: String, cap: String)] = []
    private var depositTopupCaps: [String] = []
    private var depositReads = 0
    private var buyError: Error?
    private var activated: [StorageFundingController.Purchase] = []
    private var topupQuoteDays: [UInt64] = []
    private var outcomes: [StoragePurchaseOutcome?] = []
    /// How long pricing a plan of so many days takes.
    private var quoteDelays: [UInt64: Duration] = [:]
    private var connected: [String] = []
    /// How many times connecting fails before it works.
    private var connectFailures = 0

    private func quote(depth: UInt8 = 20, days: UInt64 = 30, sufficient: Bool) -> StorageQuote {
        StorageQuote(
            depth: depth, days: days, amountPerChunk: quoteDelays[days] == nil ? "4142000000" : "\(days)", totalCostBzz: "0.4344",
            settlementDepositPlur: sufficient ? "0" : "10000000000000000", settlementDepositBzz: sufficient ? "0" : "1.0",
            capacityBytes: 1_000_000_000, accountBzzDisplay: "0.0000", accountXdai: "0.1", accountXdaiDisplay: "0.1000",
            neededBzz: sufficient ? "0" : "14344000000000000", neededBzzDisplay: sufficient ? "0.0000" : "1.4344",
            swapInput: sufficient ? "0" : "451605000000000000", xdaiRequiredDisplay: "0.5301", xdaiToSendDisplay: sufficient ? "0" : "0.4301",
            sufficientFunds: sufficient
        )
    }

    private func controller() -> StorageFundingController {
        let ffi = StorageFFI(
            quote: { [unowned self] depth, days in
                quoteCalls += 1
                if let delay = quoteDelays[days] { try await Task.sleep(for: delay) }
                return quote(depth: depth, days: days, sufficient: sufficient)
            },
            buy: { [unowned self] depth, amount, immutable, cap in
                buys.append((depth, amount, immutable, cap))
                try await Task.sleep(for: .milliseconds(20))
                if let buyError { throw buyError }
            },
            topupQuote: { [unowned self] days in
                topupQuoteDays.append(days)
                return quote(days: days, sufficient: sufficient)
            },
            topup: { [unowned self] amount, cap in
                topups.append((amount, cap))
                if let buyError { throw buyError }
            },
            status: { StorageStatus(enabled: true, batchID: "abcd") },
            settlementDeposit: { [unowned self] in
                depositReads += 1
                return deposit(needsTopUp: true)
            },
            settlementTopup: { [unowned self] cap in
                depositTopupCaps.append(cap)
                return deposit(needsTopUp: false)
            },
            deployChequebook: { "0xcheq" },
            outcome: { [unowned self] _ in outcomes.count > 1 ? outcomes.removeFirst() : outcomes.first ?? nil },
            connect: { [unowned self] batchID in
                connected.append(batchID)
                if connected.count <= connectFailures { throw Boom() }
            }
        )
        let c = StorageFundingController(ffi: ffi)
        c.onActivated = { [unowned self] purchase in activated.append(purchase) }
        keep.append(c)
        return c
    }

    private func deposit(needsTopUp: Bool) -> SettlementDeposit {
        SettlementDeposit(
            enabled: true, chequebook: "0xcheq", depositBzz: needsTopUp ? "0.0" : "1.0", targetBzz: "1.0",
            shortfallBzz: needsTopUp ? "1.0" : "0", needsTopUp: needsTopUp,
            swapInput: needsTopUp ? "380000000000000000" : "0", xdaiToSendDisplay: "0.42", sufficientFunds: true
        )
    }

    private func settle(_ c: StorageFundingController, until step: StorageFundingController.Step) async {
        await settle { c.step == step }
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    struct Boom: LocalizedError { var errorDescription: String? { "not enough xDAI: send 0.1 more" } }

    func testLoadQuotesPricesEveryPlan() async {
        let c = controller()
        await c.loadQuotes()
        XCTAssertEqual(c.quotes.count, StoragePlan.all.count)
        XCTAssertEqual(quoteCalls, StoragePlan.all.count)
        XCTAssertNil(c.error)
        XCTAssertEqual(StoragePlan.all.map(\.days), [7, 30, 30])
    }

    func testFundedNodeBuysOnceAndImmutably() async {
        sufficient = true
        let c = controller()
        let plan = StoragePlan.all[StoragePlan.defaultIndex]
        await c.start(.buy(plan))
        await settle(c, until: .done)
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(buys.count, 1)
        XCTAssertEqual(buys.first?.depth, plan.depth)
        XCTAssertEqual(buys.first?.amount, "4142000000", "the buy charges what the quote priced")
        XCTAssertEqual(buys.first?.immutable, true)
        XCTAssertEqual(buys.first?.cap, "0", "the swap cap is the quote's swap_input")
        XCTAssertEqual(activated, [.buy(plan)])
    }

    func testWaitsForPaymentThenActivatesExactlyOnce() async {
        let c = controller()
        let plan = StoragePlan.all[0]
        await c.start(.buy(plan))
        XCTAssertEqual(c.step, .payment)
        XCTAssertTrue(buys.isEmpty)
        XCTAssertEqual(c.quote?.xdaiToSendDisplay, "0.4301")

        XCTAssertEqual(c.quote?.swapInput, "451605000000000000")

        // The transfer lands; two refreshes race in (the poll and the
        // user's tap) — still one buy, capped at the quote shown when it
        // ran, not the first one.
        sufficient = true
        await c.refreshQuote()
        await c.refreshQuote()
        await settle(c, until: .done)
        XCTAssertEqual(buys.count, 1)
        XCTAssertEqual(buys.first?.cap, c.quote?.swapInput)
        XCTAssertEqual(c.step, .done)
    }

    func testFailedActivationReturnsToPaymentAndRetriesManually() async {
        sufficient = true
        buyError = Boom()
        let c = controller()
        await c.start(.buy(StoragePlan.all[0]))
        await settle { c.error != nil }
        XCTAssertEqual(c.step, .payment)
        XCTAssertEqual(c.error, "not enough xDAI: send 0.1 more")
        XCTAssertEqual(buys.count, 1)
        // No silent re-buy: a further refresh doesn't fire the buy again.
        await c.refreshQuote()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(buys.count, 1)

        buyError = nil
        await c.activate()
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(buys.count, 2)
        XCTAssertNil(c.error)
    }

    /// Ant stops waiting for a receipt after a minute, and "try again"
    /// right then bought a second plan if the first one was mined later.
    func testAnUnconfirmedPurchaseIsLookedUpBeforeAnother() async {
        sufficient = true
        buyError = Boom()
        outcomes = [.open]
        let c = controller()
        let plan = StoragePlan.all[0]
        await c.start(.buy(plan))
        await settle(c, until: .checking)
        XCTAssertEqual(c.step, .checking)
        XCTAssertNil(c.error)

        // Nothing starts another purchase meanwhile.
        await c.activate()
        await c.refreshQuote()
        await c.start(.buy(StoragePlan.all[1]))
        await c.lookUp()
        XCTAssertEqual(c.step, .checking)
        XCTAssertEqual(c.purchase, .buy(plan))
        XCTAssertEqual(buys.count, 1)

        outcomes = [.bought(batchID: "0xbatch")]
        await c.lookUp()
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(connected, ["0xbatch"], "ant takes up the plan it gave up on")
        XCTAssertEqual(activated, [.buy(plan)])
        XCTAssertEqual(buys.count, 1)
    }

    func testALostPurchaseCanBeTriedAgain() async {
        sufficient = true
        buyError = Boom()
        outcomes = [.open]
        let c = controller()
        await c.start(.buy(StoragePlan.all[0]))
        await settle(c, until: .checking)
        outcomes = [.notBought]
        await c.lookUp()
        XCTAssertEqual(c.step, .payment)
        XCTAssertEqual(c.error, StorageFundingController.notBoughtText)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(buys.count, 1, "only when the user says so")
        buyError = nil
        await c.activate()
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(buys.count, 2)
    }

    /// The plan was bought and only connecting it failed.
    func testAPlanBoughtDespiteAnErrorIsConnectedNotBoughtAgain() async {
        sufficient = true
        buyError = Boom()
        connectFailures = 2
        outcomes = [.bought(batchID: "0xbatch")]
        let c = controller()
        await c.start(.buy(StoragePlan.all[0]))
        await settle(c, until: .checking)
        XCTAssertTrue(c.isBought, "bought, but the node doesn't have it yet: not done, and not for sale again")
        XCTAssertTrue(activated.isEmpty)
        await c.lookUp()
        XCTAssertEqual(c.step, .checking)
        await c.lookUp()
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(connected.count, 3)
        XCTAssertFalse(c.isBought)
        XCTAssertNil(c.error)
        XCTAssertEqual(buys.count, 1)
    }

    /// The number was taken: nothing to wait for, and "it may still be
    /// mined" from the node would be wrong.
    func testAPurchaseThatCantBeMinedSaysSoAtOnce() async {
        sufficient = true
        buyError = Boom()
        outcomes = [.notBought]
        let c = controller()
        await c.start(.buy(StoragePlan.all[0]))
        await settle { c.error != nil }
        XCTAssertEqual(c.step, .payment)
        XCTAssertEqual(c.error, StorageFundingController.notBoughtText)
        XCTAssertEqual(buys.count, 1)
    }

    /// The swap went through before the purchase failed: what is missing,
    /// and how much may be swapped, is read again before another try.
    func testAnotherTryStartsFromAFreshPrice() async {
        sufficient = true
        buyError = Boom()
        outcomes = [.open]
        let c = controller()
        await c.start(.buy(StoragePlan.all[0]))
        await settle(c, until: .checking)
        let before = quoteCalls
        sufficient = false
        outcomes = [.notBought]
        await c.lookUp()
        XCTAssertEqual(quoteCalls, before + 1)
        XCTAssertEqual(c.quote?.sufficientFunds, false)
        XCTAssertTrue(c.didAutoActivate, "the page says that the user has to try again")
    }

    /// Two taps on Continue while the first price is on its way.
    func testAPriceForAnEarlierChoiceBuysNothing() async {
        sufficient = true
        let c = controller()
        quoteDelays = [30: .milliseconds(60), 7: .milliseconds(120)]
        async let first: Void = c.start(.buy(StoragePlan.all[1]))
        try? await Task.sleep(for: .milliseconds(10))
        async let second: Void = c.start(.buy(StoragePlan.all[0]))
        _ = await (first, second)
        await settle(c, until: .done)
        XCTAssertEqual(buys.map(\.depth), [StoragePlan.all[0].depth])
        XCTAssertEqual(buys.map(\.amount), ["7"], "the first choice's price would buy the second one")
        XCTAssertEqual(activated, [.buy(StoragePlan.all[0])])
    }

    func testAPriceThatArrivesAfterGoingBackBuysNothing() async {
        sufficient = true
        let c = controller()
        quoteDelays = [7: .milliseconds(60)]
        async let started: Void = c.start(.buy(StoragePlan.all[0]))
        try? await Task.sleep(for: .milliseconds(10))
        c.back()
        await started
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(c.step, .plan)
        XCTAssertTrue(buys.isEmpty)
    }

    func testAnUnconfirmedExtensionNeedsNoConnecting() async {
        sufficient = true
        buyError = Boom()
        outcomes = [.open]
        let c = controller()
        await c.start(.extend(days: 30))
        await settle(c, until: .checking)
        outcomes = [.bought(batchID: nil)]
        await c.lookUp()
        XCTAssertEqual(c.step, .done)
        XCTAssertEqual(topups.count, 1)
        XCTAssertTrue(connected.isEmpty)
        XCTAssertEqual(activated, [.extend(days: 30)])
    }

    func testExtendUsesTheTopupCalls() async {
        sufficient = true
        let c = controller()
        await c.start(.extend(days: 30))
        await settle(c, until: .done)
        XCTAssertEqual(topupQuoteDays, [30])
        XCTAssertEqual(topups.map(\.amount), ["4142000000"])
        XCTAssertEqual(topups.map(\.cap), ["0"])
        XCTAssertTrue(buys.isEmpty)
        XCTAssertEqual(activated, [.extend(days: 30)])
    }

    func testBackClearsThePurchase() async {
        let c = controller()
        await c.start(.buy(StoragePlan.all[0]))
        c.back()
        XCTAssertEqual(c.step, .plan)
        XCTAssertNil(c.purchase)
        XCTAssertNil(c.quote)
    }

    func testDepositRefreshAndTopUp() async {
        let c = controller()
        await c.refreshDeposit()
        XCTAssertEqual(c.deposit?.needsTopUp, true)
        await c.topUpDeposit()
        XCTAssertEqual(depositTopupCaps, ["380000000000000000"], "capped at the shown status's swap_input")
        XCTAssertEqual(c.deposit?.needsTopUp, false)
        XCTAssertNil(c.depositError)
        let connected = await c.connectedPlanBatchID()
        XCTAssertEqual(connected, "abcd")
    }

    func testDepositTopUpWithNothingShownReadsTheStatusFirst() async {
        let c = controller()
        await c.topUpDeposit()
        XCTAssertEqual(depositReads, 1)
        XCTAssertEqual(depositTopupCaps, ["380000000000000000"])
        XCTAssertEqual(c.deposit?.needsTopUp, false)
    }
}
