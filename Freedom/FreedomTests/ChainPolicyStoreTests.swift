import SwiftData
import XCTest
@testable import Freedom

/// Persisted per-chain routing policy and the seed snapshot on
/// `ChainRecord`: defaults, round trip, sanitizing, the mainnet policy
/// sharing the ENS quorum keys, user-added vs shipped endpoints, reset,
/// and the seed refresh for records from older builds.
@MainActor
final class ChainPolicyStoreTests: XCTestCase {
    private var container: ModelContainer!
    private var settings: SettingsStore!
    private var store: ChainStore!

    override func setUp() async throws {
        container = try inMemoryContainer(for: ChainRecord.self)
        settings = SettingsStore(defaults: UserDefaults(suiteName: "ChainPolicy-\(UUID().uuidString)")!)
        store = ChainStore(context: container.mainContext, settings: settings)
    }

    private func addBase() throws {
        try store.addChain(
            id: 8453, displayName: "Base", nativeName: "Ether", nativeSymbol: "ETH", nativeDecimals: 18,
            explorerBase: "https://basescan.org", pollIntervalSeconds: 2,
            rpcURLs: ["https://mainnet.base.org", "https://base-rpc.publicnode.com"]
        )
    }

    // MARK: - Policy

    func testFreshRecordsCarryDesktopDefaults() async throws {
        XCTAssertEqual(store.policy(forChainID: 1).readOrder, [.myotis, .colibri, .quorum, .direct])
        XCTAssertEqual(store.policy(forChainID: 100).broadcastOrder, [.myotis, .direct])
        try addBase()
        XCTAssertEqual(store.policy(forChainID: 8453).readOrder, [.quorum, .direct])
        XCTAssertEqual(store.policy(forChainID: 8453).broadcastOrder, [.direct])
        XCTAssertEqual(store.policy(forChainID: 8453).quorumK, 3)
    }

    func testPolicyRoundTripsAndBumpsVersion() async throws {
        try addBase()
        let before = store.version
        var policy = store.policy(forChainID: 8453)
        policy.readOrder = [.direct, .quorum]
        policy.quorumK = 4
        policy.quorumM = 3
        policy.quorumTimeoutMs = 900
        policy.proverURL = "https://prover.example"
        policy.zkProof = false
        store.updatePolicy(forChainID: 8453, policy)
        XCTAssertGreaterThan(store.version, before)
        let stored = store.policy(forChainID: 8453)
        XCTAssertEqual(stored.readOrder, [.direct, .quorum])
        XCTAssertEqual(stored.quorumK, 4)
        XCTAssertEqual(stored.quorumM, 3)
        XCTAssertEqual(stored.quorumTimeoutMs, 900)
        XCTAssertEqual(stored.proverURL, "https://prover.example")
        XCTAssertFalse(stored.zkProof)
        // A second store over the same context reads the same record.
        let reopened = ChainStore(context: container.mainContext, settings: settings)
        XCTAssertEqual(reopened.policy(forChainID: 8453), stored)
    }

    func testImpossibleQuorumNumbersAreClampedOnWrite() async throws {
        try addBase()
        var policy = store.policy(forChainID: 8453)
        policy.quorumK = 2
        policy.quorumM = 5
        policy.quorumTimeoutMs = 10
        store.updatePolicy(forChainID: 8453, policy)
        let stored = store.policy(forChainID: 8453)
        XCTAssertEqual(stored.quorumM, 2)
        XCTAssertEqual(stored.quorumTimeoutMs, ChainAccessPolicy.minimumTimeoutMs)
    }

    func testMainnetPolicySharesTheENSQuorumKeys() async throws {
        settings.ensQuorumK = 5
        settings.ensQuorumM = 4
        settings.ensColibriProverUrl = "https://my-prover.example"
        settings.ensColibriZkProof = false
        let policy = store.policy(forChainID: 1)
        XCTAssertEqual(policy.quorumK, 5)
        XCTAssertEqual(policy.quorumM, 4)
        XCTAssertEqual(policy.proverURL, "https://my-prover.example")
        XCTAssertFalse(policy.zkProof)

        var edited = policy
        edited.quorumK = 3
        edited.quorumM = 2
        edited.proverURL = ""
        edited.zkProof = true
        store.updatePolicy(forChainID: 1, edited)
        XCTAssertEqual(settings.ensQuorumK, 3, "the Chains page and the ENS page edit one value")
        XCTAssertEqual(settings.ensQuorumM, 2)
        XCTAssertEqual(settings.ensColibriProverUrl, "")
        XCTAssertTrue(settings.ensColibriZkProof)
    }

    // MARK: - What the engine is told

    private func setup(_ id: Int) throws -> ChainSetup {
        try XCTUnwrap(ChainSetup.all(in: store, settings).first { $0.id == id })
    }

    func testTheEngineGetsTheStoredPolicy() async throws {
        var policy = store.policy(forChainID: 100)
        policy.readOrder = [.direct]
        store.updatePolicy(forChainID: 100, policy)
        XCTAssertEqual(try setup(100).policy.readOrder, [.direct])
        // Tiers the chain doesn't have, stored by an older build, are dropped.
        try addBase()
        var base = store.policy(forChainID: 8453)
        base.readOrder = [.myotis, .colibri, .direct]
        store.updatePolicy(forChainID: 8453, base)
        let known = try setup(8453)
        XCTAssertEqual(known.name, "Base")
        XCTAssertEqual(known.policy.readOrder, [.direct])
        XCTAssertNil(known.prover)
        XCTAssertFalse(known.hasLightClient)
    }

    func testTheEngineGetsTheServersInOrder() async throws {
        store.updateRPCURLs(forChainID: 100, [
            "https://my.node/key", " https://my.node/key ", "not a server", "ftp://files.example", ChainStore.gnosisURLs[0],
        ])
        XCTAssertEqual(try setup(100).servers, [
            .init(url: URL(string: "https://my.node/key")!, isUsersOwn: true),
            .init(url: URL(string: ChainStore.gnosisURLs[0])!, isUsersOwn: false),
        ])
        store.updateRPCURLs(forChainID: 100, (0..<80).map { "https://n\($0).example" })
        XCTAssertEqual(try setup(100).servers.count, 64, "the engine takes no more")
    }

    func testTheProverAndTheLightClient() async throws {
        XCTAssertEqual(try setup(1).prover?.absoluteString, ColibriProver.mainnetProver)
        XCTAssertNotNil(try setup(100).prover)
        var policy = store.policy(forChainID: 100)
        policy.proverURL = "https://prover.example"
        store.updatePolicy(forChainID: 100, policy)
        XCTAssertEqual(try setup(100).prover?.absoluteString, "https://prover.example")
        settings.setMyotisNetworkEnabled(.gnosis, false)
        XCTAssertTrue(try setup(1).hasLightClient)
        XCTAssertFalse(try setup(100).hasLightClient)
    }

    /// It is asked for before every read, so it isn't worked out each time.
    func testItIsWorkedOutAgainOnlyAfterAChange() async {
        var count = 0
        let setups = Derived { [store, settings] in
            count += 1
            return ChainSetup.all(in: store!, settings!)
        }
        let first = setups()
        XCTAssertEqual(setups(), first)
        XCTAssertEqual(count, 1)
        store.updateRPCURLs(forChainID: 1, ["https://my.node"])
        XCTAssertNotEqual(setups(), first)
        settings.ensQuorumK = 5
        XCTAssertEqual(setups().first { $0.id == 1 }?.policy.quorumK, 5)
        settings.setMyotisNetworkEnabled(.mainnet, false)
        XCTAssertEqual(setups().first { $0.id == 1 }?.hasLightClient, false)
        XCTAssertEqual(setups().count, first.count)
        XCTAssertEqual(count, 4)
    }

    // MARK: - Endpoints

    func testShippedAndUserAddedEndpoints() async throws {
        XCTAssertEqual(store.defaultRPCURLs(forChainID: 1), SettingsStore.defaultPublicRpcProviders)
        XCTAssertTrue(store.userAddedRPCURLs(forChainID: 1).isEmpty)
        let shipped = SettingsStore.defaultPublicRpcProviders
        store.updateRPCURLs(forChainID: 1, ["https://my.node", shipped[0].uppercased()] + shipped)
        XCTAssertEqual(store.userAddedRPCURLs(forChainID: 1), ["https://my.node"], "however it is written")
        store.resetRPCURLs(forChainID: 1)
        XCTAssertEqual(store.rpcURLs(forChainID: 1), SettingsStore.defaultPublicRpcProviders)
    }

    func testCustomChainSnapshotIsItsInitialList() async throws {
        try addBase()
        XCTAssertEqual(store.defaultRPCURLs(forChainID: 8453), ["https://mainnet.base.org", "https://base-rpc.publicnode.com"])
        store.updateRPCURLs(forChainID: 8453, ["https://mine.example", "https://mainnet.base.org"])
        XCTAssertEqual(store.userAddedRPCURLs(forChainID: 8453), ["https://mine.example"])
        store.resetRPCURLs(forChainID: 8453)
        XCTAssertEqual(store.rpcURLs(forChainID: 8453).count, 2)
    }

    // MARK: - Seed refresh

    /// A record seeded by an older build carries the old list and no
    /// snapshot: dead defaults go, the user's own endpoint stays first.
    func testOlderBuildRecordIsRefreshedKeepingUserEndpoints() async throws {
        let legacy = Array(SettingsStore.legacyPublicRpcProviders).sorted()
        let record = try XCTUnwrap(container.mainContext.fetchRecord(id: 1))
        record.rpcURLs = ["https://my.node"] + legacy
        record.defaultRPCURLs = []
        try container.mainContext.save()

        let refreshed = ChainStore(context: container.mainContext, settings: settings)
        XCTAssertEqual(refreshed.rpcURLs(forChainID: 1), ["https://my.node"] + SettingsStore.defaultPublicRpcProviders)
        XCTAssertEqual(refreshed.defaultRPCURLs(forChainID: 1), SettingsStore.defaultPublicRpcProviders)
        XCTAssertEqual(refreshed.userAddedRPCURLs(forChainID: 1), ["https://my.node"])
    }

    /// gateway.fm fronts the same Tenderly account as gnosischain, so it
    /// was retired: installs seeded with it — with or without a snapshot
    /// of that seed — lose it and keep their own endpoints.
    func testGnosisRecordDropsRetiredGatewayFm() async throws {
        let previousSeed = [
            "https://rpc.gnosischain.com", "https://gnosis-rpc.publicnode.com",
            "https://gnosis.drpc.org", "https://rpc.gnosis.gateway.fm",
        ]
        for snapshot in [previousSeed, []] {
            let record = try XCTUnwrap(container.mainContext.fetchRecord(id: 100))
            record.rpcURLs = ["https://my.gnosis.node"] + previousSeed
            record.defaultRPCURLs = snapshot
            try container.mainContext.save()

            let refreshed = ChainStore(context: container.mainContext, settings: settings)
            let seed = ChainStore.gnosisURLs
            XCTAssertFalse(seed.contains("https://rpc.gnosis.gateway.fm"))
            XCTAssertEqual(refreshed.rpcURLs(forChainID: 100), ["https://my.gnosis.node"] + seed, "snapshot: \(snapshot.count)")
            XCTAssertEqual(refreshed.defaultRPCURLs(forChainID: 100), seed)
        }
    }

    func testPrivateOnlyRecordIsLeftAlone() async throws {
        let record = try XCTUnwrap(container.mainContext.fetchRecord(id: 1))
        record.rpcURLs = ["https://my.node"]
        record.defaultRPCURLs = []
        try container.mainContext.save()
        let refreshed = ChainStore(context: container.mainContext, settings: settings)
        XCTAssertEqual(refreshed.rpcURLs(forChainID: 1), ["https://my.node"], "a deliberately private list gets no public endpoints injected")
        XCTAssertEqual(refreshed.defaultRPCURLs(forChainID: 1), SettingsStore.defaultPublicRpcProviders)
    }

    func testRefreshIsIdempotent() async throws {
        let again = ChainStore(context: container.mainContext, settings: settings)
        XCTAssertEqual(again.rpcURLs(forChainID: 100), ChainStore.gnosisURLs)
        XCTAssertEqual(again.version, 0, "no seed and no refresh write on an up-to-date store")
    }
}

private extension ModelContext {
    func fetchRecord(id: Int) throws -> ChainRecord? {
        try fetch(FetchDescriptor<ChainRecord>()).first { $0.id == id }
    }
}
