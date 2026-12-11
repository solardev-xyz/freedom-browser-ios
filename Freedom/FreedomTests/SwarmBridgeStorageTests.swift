import XCTest
@testable import Freedom

/// Bridge-level storage extension (SWIP storage §"Test Cases" where they
/// don't need a chain): the grant before any owner check, the first add
/// always prompting, re-adds under auto-approve, claims across origins,
/// the limit, uncertain connects, status and sign-in.
@MainActor
final class SwarmBridgeStorageTests: XCTestCase {
    private var fixture: SwarmBridgeTestFixture!
    private let origin = OriginIdentity.from(string: "https://storage.example/app")!
    private let other = OriginIdentity.from(string: "https://other.example")!
    private let batch = SwarmStorageTests.batch
    private let relay = "wss://relay.storage.example/chunks/stream"

    override func setUp() async throws {
        fixture = try await SwarmBridgeTestFixture()
        fixture.permissionStore.grant(origin: origin.key)
        fixture.permissionStore.grant(origin: other.key)
        fixture.stubs.storageChain = SwarmStorageTests.chain()
    }

    override func tearDown() async throws {
        try await fixture.tearDownAsync()
        fixture = nil
    }

    private var lastError: [String: Any]? { fixture.recorder.errors.last?.dict }
    private var lastReason: String? { (lastError?["data"] as? [String: Any])?["reason"] as? String }
    private var lastResult: [String: Any]? { fixture.recorder.results.last?.value as? [String: Any] }

    private func parkedOperations(_ body: () async -> Void) async -> [SwarmStorageDetails.Operation] {
        var seen: [SwarmStorageDetails.Operation] = []
        let previous = fixture.host.onParked
        fixture.host.onParked = { request in
            if case .swarmStorage(let details) = request.kind { seen.append(details.operation) }
            previous?(request)
        }
        await body()
        fixture.host.onParked = previous
        return seen
    }

    private func add(_ origin: OriginIdentity, relay: String? = nil, id: Int = 1) async {
        var params: [String: Any] = ["batchId": "0x" + batch]
        if let relay { params["relay"] = relay }
        await fixture.dispatch(method: "swarm_addBatch", params: params, origin: origin, id: id)
    }

    // MARK: - Capabilities

    func testCapabilitiesAnnounceStorageBeforeAccess() async throws {
        await fixture.dispatch(method: "swarm_getCapabilities", origin: OriginIdentity.from(string: "https://new.example")!)
        let caps = try XCTUnwrap(lastResult)
        XCTAssertTrue((caps["features"] as? [String])?.contains("storage") == true)
        XCTAssertEqual(caps["storageOwnerModes"] as? [String], ["bee-wallet"])
        XCTAssertEqual((caps["limits"] as? [String: Any])?["maxStorageBatchesPerOrigin"] as? Int, 16)
    }

    // MARK: - Owner

    func testOwnerNeedsTheGrantThenNeverPrompts() async throws {
        fixture.setNextDecision(.approved)
        let first = await parkedOperations {
            await fixture.dispatch(method: "swarm_getStorageOwner", origin: origin)
        }
        XCTAssertEqual(first, [.grant])
        XCTAssertEqual(lastResult?["owner"] as? String, SwarmStorageTests.nodeWallet)
        XCTAssertEqual(lastResult?["identityMode"] as? String, "bee-wallet")
        XCTAssertTrue(fixture.permissionStore.hasStorageGrant(origin.key))

        let again = await parkedOperations {
            await fixture.dispatch(method: "swarm_getStorageOwner", origin: origin, id: 2)
        }
        XCTAssertEqual(again, [])
        XCTAssertEqual(lastResult?["owner"] as? String, SwarmStorageTests.nodeWallet)
    }

    func testRejectedGrantIs4001() async {
        fixture.setNextDecision(.denied)
        await fixture.dispatch(method: "swarm_getStorageOwner", origin: origin)
        XCTAssertEqual(lastError?["code"] as? Int, 4001)
        XCTAssertFalse(fixture.permissionStore.hasStorageGrant(origin.key))
    }

    func testNotConnectedIs4100() async {
        let stranger = OriginIdentity.from(string: "https://stranger.example")!
        await fixture.dispatch(method: "swarm_getStorageOwner", origin: stranger)
        XCTAssertEqual(lastError?["code"] as? Int, 4100)
        XCTAssertEqual(lastReason, "not_connected")
    }

    /// SWIP: an origin without the grant gets the grant prompt, and its
    /// rejection is 4001, never `not_batch_owner`; no chain read happens.
    func testAddWithoutGrantPromptsBeforeAnyOwnerCheck() async {
        fixture.stubs.storageChain = SwarmStorageTests.chain(owner: SwarmStorageTests.otherOwner)
        fixture.setNextDecision(.denied)
        await add(origin)
        XCTAssertEqual(lastError?["code"] as? Int, 4001)
        XCTAssertEqual(fixture.stubs.storageChainCalls, 0)
    }

    // MARK: - Adding

    func testFirstAddPromptsEvenWithAutoApprove() async throws {
        fixture.permissionStore.grantStorage(origin: origin.key)
        fixture.permissionStore.setAutoApproveStorage(origin: origin.key, enabled: true)
        fixture.setNextDecision(.approved)
        let parked = await parkedOperations { await add(origin, relay: relay) }
        guard case .add(let shown) = parked.first else { return XCTFail("expected the add prompt, got \(parked)") }
        XCTAssertEqual(shown.relayHost, "relay.storage.example")
        XCTAssertFalse(shown.addedBefore)
        XCTAssertEqual(lastResult?["added"] as? Bool, true)
        XCTAssertEqual(fixture.stubs.storageConnects.map(\.relay), [relay])
        XCTAssertEqual(fixture.storageClaims.claimant(of: batch), origin.key)
    }

    func testReAddUnderAutoApproveSkipsThePromptAndKeepsTheRelay() async {
        fixture.permissionStore.grantStorage(origin: origin.key)
        fixture.permissionStore.setAutoApproveStorage(origin: origin.key, enabled: true)
        fixture.storageClaims.record(batchId: batch, origin: origin.key, relay: relay)
        fixture.stubs.storageStamps = [["batchID": batch, "usable": true, "depth": 18, "bucketDepth": 16,
                                        "utilization": 0, "batchTTL": 3600]]
        let parked = await parkedOperations { await add(origin) }
        XCTAssertEqual(parked, [])
        XCTAssertEqual(fixture.stubs.storageConnects.map(\.relay), [relay], "no relay given keeps the old one")
        let batchStatus = lastResult?["batch"] as? [String: Any]
        XCTAssertEqual(batchStatus?["usable"] as? Bool, true)
        XCTAssertEqual(batchStatus?["relay"] as? String, relay)
    }

    func testAnotherOriginsBatchIsInUseEvenWhileItIsDisconnected() async {
        fixture.storageClaims.record(batchId: batch, origin: other.key, relay: nil)
        fixture.permissionStore.revoke(origin: other.key)
        fixture.permissionStore.grantStorage(origin: origin.key)
        await add(origin, relay: relay)
        XCTAssertEqual(lastReason, "batch_in_use")
        XCTAssertTrue(fixture.stubs.storageConnects.isEmpty)
        XCTAssertEqual(fixture.storageClaims.claimant(of: batch), other.key)
    }

    func testTheUsersOwnBatchIsInUse() async {
        fixture.permissionStore.grantStorage(origin: origin.key)
        fixture.stubs.storageStamps = [["batchID": "0x" + batch]]
        await add(origin)
        XCTAssertEqual(lastReason, "batch_in_use")
    }

    func testInvalidParamsBeforeAnything() async {
        await fixture.dispatch(method: "swarm_addBatch", params: ["batchId": "nope"], origin: origin)
        XCTAssertEqual(lastReason, "invalid_batch_id")
        await fixture.dispatch(method: "swarm_addBatch", params: ["batchId": batch, "relay": "http://example.com/chunks/stream"],
                               origin: origin, id: 2)
        XCTAssertEqual(lastReason, "invalid_relay")
        await fixture.dispatch(method: "swarm_addBatch", params: ["batchId": batch, "depth": 20], origin: origin, id: 3)
        XCTAssertEqual(lastReason, "unsupported_option")
        XCTAssertEqual(fixture.stubs.storageChainCalls, 0)
    }

    func testLimitExceeded() async {
        fixture.permissionStore.grantStorage(origin: origin.key)
        for n in 0..<SwarmStorage.maxBatchesPerOrigin {
            fixture.storageClaims.record(batchId: String(format: "%064x", n + 1), origin: origin.key, relay: nil)
        }
        await add(origin)
        XCTAssertEqual(lastReason, "limit_exceeded")
        let data = lastError?["data"] as? [String: Any]
        XCTAssertEqual(data?["limit"] as? Int, 16)
        XCTAssertEqual(data?["actual"] as? Int, 16)
    }

    func testARefusedConnectDropsTheClaimAndNoAnswerKeepsIt() async {
        fixture.permissionStore.grantStorage(origin: origin.key)
        fixture.stubs.storageConnect = .status(403, "")
        fixture.setNextDecision(.approved)
        await add(origin)
        XCTAssertEqual(lastReason, "not_batch_owner")
        XCTAssertNil(fixture.storageClaims.claimant(of: batch))

        fixture.stubs.storageConnect = .noAnswer("timed out")
        fixture.setNextDecision(.approved)
        await add(origin, id: 2)
        XCTAssertEqual(lastError?["code"] as? Int, 4900)
        XCTAssertEqual(fixture.storageClaims.claimant(of: batch), origin.key, "kept, so the site can retry")

        // The retry is a re-add: no claim refusal, and it goes through.
        fixture.stubs.storageConnect = .adopted
        fixture.setNextDecision(.approved)
        await add(origin, id: 3)
        XCTAssertEqual(lastResult?["added"] as? Bool, true)
    }

    // MARK: - Status

    func testStatusListsOnlyThisOriginsBatches() async throws {
        fixture.permissionStore.grantStorage(origin: origin.key)
        let mine = batch
        let theirs = String(repeating: "cd", count: 32)
        fixture.storageClaims.record(batchId: mine, origin: origin.key, relay: relay)
        fixture.storageClaims.record(batchId: theirs, origin: other.key, relay: nil)
        fixture.stubs.storageStamps = [
            ["batchID": mine, "usable": false, "propagating": true, "depth": 18, "bucketDepth": 16, "utilization": 0, "batchTTL": 3600],
            ["batchID": theirs, "usable": true, "depth": 18, "bucketDepth": 16, "utilization": 0, "batchTTL": 3600],
        ]
        await fixture.dispatch(method: "swarm_getStorageStatus", origin: origin)
        let batches = try XCTUnwrap(lastResult?["batches"] as? [[String: Any]])
        XCTAssertEqual(batches.map { $0["batchId"] as? String }, [mine])
        XCTAssertEqual(batches.first?["reason"] as? String, "propagating")
    }

    /// SWIP §"Revocation": a site whose storage grant is gone stops
    /// seeing its batches; granted again, it sees them again.
    func testRevokedStorageHidesBatchesUntilGrantedAgain() async throws {
        fixture.storageClaims.record(batchId: batch, origin: origin.key, relay: nil)
        fixture.setNextDecision(.denied)
        await fixture.dispatch(method: "swarm_getStorageStatus", origin: origin)
        XCTAssertEqual(lastError?["code"] as? Int, 4001)

        fixture.setNextDecision(.approved)
        await fixture.dispatch(method: "swarm_getStorageStatus", origin: origin, id: 2)
        let batches = try XCTUnwrap(lastResult?["batches"] as? [[String: Any]])
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first?["reason"] as? String, "not-on-node")
    }

    // MARK: - Sign-in

    func testSignInPromptsUnlessAutoApproved() async throws {
        fixture.permissionStore.grantStorage(origin: origin.key)
        fixture.setNextDecision(.approved)
        let parked = await parkedOperations {
            await fixture.dispatch(method: "swarm_signIn", params: ["nonce": "8f3a2c1d9e7b4a60"], origin: origin)
        }
        XCTAssertEqual(parked, [.signIn(domain: "storage.example")])
        let result = try XCTUnwrap(lastResult)
        XCTAssertEqual(result["address"] as? String, SwarmStorageTests.nodeWallet)
        let message = try XCTUnwrap(result["message"] as? String)
        XCTAssertTrue(message.hasPrefix("storage.example wants you to sign in with your Ethereum account:\n\(SwarmStorageTests.nodeWallet)\n"))
        XCTAssertEqual((result["signature"] as? String)?.count, 132)

        fixture.permissionStore.setAutoApproveStorage(origin: origin.key, enabled: true)
        let auto = await parkedOperations {
            await fixture.dispatch(method: "swarm_signIn", params: ["nonce": "abcdefgh12"], origin: origin, id: 2)
        }
        XCTAssertEqual(auto, [])
        XCTAssertNotNil(lastResult?["signature"])
    }

    func testSignInOnlyFromWebOrigins() async {
        let ens = OriginIdentity.from(string: "myapp.eth")!
        fixture.permissionStore.grant(origin: ens.key)
        await fixture.dispatch(method: "swarm_signIn", params: ["nonce": "abcdefgh"], origin: ens)
        XCTAssertEqual(lastReason, "unsupported_origin")
        await fixture.dispatch(method: "swarm_signIn", params: ["nonce": "short"], origin: origin, id: 2)
        XCTAssertEqual(lastReason, "invalid_params")
    }

    // MARK: - Manifest

    func testManifestStorageProjectsTheGrantAndAutoApprove() {
        XCTAssertEqual(SwarmManifestCapability.storage.projections, [.connection, .storageGrant, .autoApproveStorage])
    }
}
