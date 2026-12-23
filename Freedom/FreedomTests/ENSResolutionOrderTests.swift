import XCTest
@testable import Freedom

/// The order in which the ways to look up a name are tried, and what an
/// update makes of an older one.
///
/// Tests are `async` so that the `@MainActor SettingsStore` locals go away on
/// the main actor. In a synchronous one that aborts.
@MainActor
final class ENSResolutionOrderTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "ENSOrder-\(UUID().uuidString)")!
    }

    private func save(order: [String], enabled: [String]) {
        defaults.set(order, forKey: "ensResolutionOrder")
        defaults.set(enabled, forKey: "ensResolutionEnabled")
        defaults.set(true, forKey: "ensResolutionOrderMigrated")
    }

    func testANewInstall() async {
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.ensResolutionOrder, [.myotis, .quorum, .direct])
        XCTAssertEqual(store.ensEnabledResolutionMethods, [.myotis, .quorum])
        XCTAssertTrue(store.ensPreferVerified)
        XCTAssertTrue(store.myotisNodeEnabled)
    }

    func testWhatTheUserChoseStays() async {
        let first = SettingsStore(defaults: defaults)
        first.setResolutionOrder([.quorum, .direct, .myotis])
        first.setResolutionMethod(.myotis, enabled: false)
        first.setResolutionMethod(.direct, enabled: true)
        first.ensPreferVerified = false
        let relaunch = SettingsStore(defaults: defaults)
        XCTAssertEqual(relaunch.ensResolutionOrder, [.quorum, .direct, .myotis])
        XCTAssertEqual(relaunch.ensEnabledResolutionMethods, [.quorum, .direct])
        XCTAssertFalse(relaunch.ensPreferVerified)
    }

    func testEveryMethodIsListedOnce() async {
        let store = SettingsStore(defaults: defaults)
        store.setResolutionOrder([.direct, .direct])
        XCTAssertEqual(store.ensResolutionOrder, [.direct, .myotis, .quorum])
    }

    // MARK: - An order saved while Colibri was a method

    func testColibriGivesWayToTheQuorum() async {
        // The default until now: nothing the user has to notice.
        save(order: ["myotis", "colibri", "quorum", "user-configured"], enabled: ["colibri", "myotis", "quorum"])
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.ensResolutionOrder, [.myotis, .quorum, .direct])
        XCTAssertEqual(store.ensEnabledResolutionMethods, [.myotis, .quorum])
        XCTAssertFalse(defaults.stringArray(forKey: "ensResolutionOrder")!.contains("colibri"))
    }

    func testColibriFirstBecomesTheLightClientThenTheQuorum() async {
        save(order: ["colibri", "user-configured", "myotis", "quorum"], enabled: ["colibri", "myotis", "user-configured"])
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.ensResolutionOrder, [.myotis, .quorum, .direct])
        XCTAssertEqual(store.ensEnabledResolutionMethods, [.myotis, .quorum, .direct])
    }

    func testColibriWithoutTheLightClientBecomesTheQuorumAlone() async {
        save(order: ["user-configured", "colibri", "myotis", "quorum"], enabled: ["colibri", "user-configured"])
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.ensResolutionOrder, [.direct, .quorum, .myotis])
        XCTAssertEqual(store.ensEnabledResolutionMethods, [.direct, .quorum])
    }

    func testColibriThatWasOffChangesNothing() async {
        save(order: ["colibri", "myotis", "user-configured", "quorum"], enabled: ["myotis", "user-configured"])
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.ensResolutionOrder, [.myotis, .direct, .quorum])
        XCTAssertEqual(store.ensEnabledResolutionMethods, [.myotis, .direct])
    }

    // MARK: - From before there was an order

    func testTheUsersOwnServerStaysTheOnlyOne() async {
        defaults.set("user-configured", forKey: "ensResolutionMethod")
        defaults.set(true, forKey: "ensResolutionMethodMigrated")
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.ensEnabledResolutionMethods, [.myotis, .direct], "nothing public after it")
    }

    func testTheOldestSwitchForAnOwnServer() async {
        defaults.set(true, forKey: "enableEnsCustomRpc")
        let first = SettingsStore(defaults: defaults)
        XCTAssertEqual(first.ensEnabledResolutionMethods, [.myotis, .direct])
        first.ensResolutionEnabled = [.quorum]
        let relaunch = SettingsStore(defaults: defaults)
        XCTAssertEqual(relaunch.ensEnabledResolutionMethods, [.quorum], "the old switch counts once")
    }

    /// The quorum with its switch off was one server alone.
    func testOneServerInsteadOfSeveralStaysOne() async {
        defaults.set("quorum", forKey: "ensResolutionMethod")
        defaults.set(true, forKey: "ensResolutionMethodMigrated")
        defaults.set(false, forKey: "enableEnsQuorum")
        for launch in 1...2 {
            let store = SettingsStore(defaults: defaults)
            XCTAssertEqual(store.ensResolutionOrder, [.myotis, .quorum, .direct], "launch \(launch)")
            XCTAssertEqual(store.ensEnabledResolutionMethods, [.myotis, .direct], "launch \(launch)")
        }
    }

    func testAnyOtherOldChoiceBecomesTheDefault() async {
        defaults.set("colibri", forKey: "ensResolutionMethod")
        defaults.set(true, forKey: "ensResolutionMethodMigrated")
        XCTAssertEqual(SettingsStore(defaults: defaults).ensEnabledResolutionMethods, [.myotis, .quorum])

        defaults = UserDefaults(suiteName: "ENSOrder-\(UUID().uuidString)")!
        defaults.set("quorum", forKey: "ensResolutionMethod")
        defaults.set(true, forKey: "ensResolutionMethodMigrated")
        XCTAssertEqual(SettingsStore(defaults: defaults).ensEnabledResolutionMethods, [.myotis, .quorum])
    }
}
