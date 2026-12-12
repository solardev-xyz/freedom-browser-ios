import BigInt
import web3
import XCTest
@testable import Freedom

/// SWIP storage extension: the pure parts (`SwarmStorage`), the node and
/// chain checks (`SwarmStorageService` against stubs) and the claim store.
/// Mirrors desktop's `storage-service.test.js` where the rules are shared.
@MainActor
final class SwarmStorageTests: XCTestCase {
    static let batch = String(repeating: "ab", count: 32)
    static let nodeWallet = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8"
    static let otherOwner = "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC"

    // MARK: - Sign-in (the SWIP's test vector)

    func testSignInMessageAndSignatureMatchTheSWIPVector() throws {
        let key = try XCTUnwrap(Data(hex: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"))
        let issuedAt = try XCTUnwrap(SwarmStorage.parseRFC3339("2026-11-29T12:00:00Z"))
        let origin = try XCTUnwrap(OriginIdentity.from(string: "https://storage.example/app"))
        let site = try XCTUnwrap(SwarmStorage.signInOrigin(origin))
        let message = SwarmStorage.signInMessage(
            scheme: site.scheme, domain: site.domain, uri: site.uri,
            address: "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266",
            nonce: "8f3a2c1d9e7b4a60", issuedAt: issuedAt, expirationTime: nil
        )
        XCTAssertEqual(message, """
            storage.example wants you to sign in with your Ethereum account:
            0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266

            Sign in with the key that owns your Swarm storage.

            URI: https://storage.example
            Version: 1
            Chain ID: 100
            Nonce: 8f3a2c1d9e7b4a60
            Issued At: 2026-11-29T12:00:00Z
            Resources:
            - urn:swarm-provider:storage-owner
            """)
        XCTAssertEqual(
            try SwarmStorage.signPersonal(message: message, privateKey: key),
            "0xc89c8332bf0d94987fc1dc3490b18edac0ec4cf4ef96af01e29802fb3218d0ac"
                + "6b86ccc92ae384d493018698ce7f2d54bf158ab8c1adc6f2ff3d62c5704c065c1c"
        )
    }

    func testSignInMessageCarriesExpiryAndHttpScheme() throws {
        let origin = try XCTUnwrap(OriginIdentity.from(string: "http://127.0.0.1:4175/"))
        let site = try XCTUnwrap(SwarmStorage.signInOrigin(origin))
        XCTAssertEqual(site.domain, "127.0.0.1:4175")
        let message = SwarmStorage.signInMessage(
            scheme: site.scheme, domain: site.domain, uri: site.uri, address: Self.nodeWallet,
            nonce: "abcdefgh", issuedAt: Date(timeIntervalSince1970: 0), expirationTime: "2030-01-01T00:00:00Z"
        )
        XCTAssertTrue(message.hasPrefix("http://127.0.0.1:4175 wants you to sign in"))
        XCTAssertTrue(message.contains("\nURI: http://127.0.0.1:4175\n"))
        XCTAssertTrue(message.contains("\nIssued At: 1970-01-01T00:00:00Z\nExpiration Time: 2030-01-01T00:00:00Z\nResources:"))
    }

    /// Only web origins sign in: a server checks domain and URI against
    /// its own. ENS, bzz, ipfs and remote plain-http pages can't.
    func testOnlyHttpsAndLoopbackOriginsSignIn() {
        XCTAssertNotNil(SwarmStorage.signInOrigin(OriginIdentity.from(string: "https://a.example")!))
        XCTAssertNotNil(SwarmStorage.signInOrigin(OriginIdentity.from(string: "http://localhost:3000")!))
        for raw in ["http://a.example", "myapp.eth", "bzz://abc", "ipfs://QmABC", "rad://z123"] {
            XCTAssertNil(SwarmStorage.signInOrigin(OriginIdentity.from(string: raw)!), raw)
        }
    }

    func testSignInParams() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try SwarmStorage.signInRequest(["nonce": "abcd1234"], now: now).nonce, "abcd1234")
        for bad: [String: Any] in [[:], ["nonce": "short"], ["nonce": "has space1"], ["nonce": "ümlautsss"], ["nonce": 12345678]] {
            XCTAssertThrowsError(try SwarmStorage.signInRequest(bad, now: now)) { error in
                XCTAssertEqual((error as? SwarmStorage.Failure)?.reason, "invalid_params")
            }
        }
        XCTAssertThrowsError(try SwarmStorage.signInRequest(["nonce": "abcd1234", "expirationTime": "tomorrow"], now: now))
        XCTAssertThrowsError(try SwarmStorage.signInRequest(["nonce": "abcd1234", "expirationTime": "2020-01-01T00:00:00Z"], now: now))
        XCTAssertEqual(
            try SwarmStorage.signInRequest(["nonce": "abcd1234", "expirationTime": "2030-01-01T00:00:00.5+02:00"], now: now)
                .expirationTime,
            "2030-01-01T00:00:00.5+02:00"
        )
        XCTAssertThrowsError(try SwarmStorage.signInRequest(["nonce": "abcd1234", "statement": "x"], now: now)) { error in
            XCTAssertEqual((error as? SwarmStorage.Failure)?.reason, "unsupported_option")
            XCTAssertEqual((error as? SwarmStorage.Failure)?.details, .option("statement"))
        }
    }

    // MARK: - Parameters

    func testBatchIdNormalisation() {
        XCTAssertEqual(SwarmStorage.normalizeBatchId("0x" + Self.batch.uppercased()), Self.batch)
        XCTAssertEqual(SwarmStorage.normalizeBatchId(Self.batch), Self.batch)
        for bad: Any in [String(Self.batch.dropLast()), Self.batch + "a", "0X" + Self.batch,
                         String(Self.batch.dropLast()) + "g", 42] {
            XCTAssertNil(SwarmStorage.normalizeBatchId(bad), "\(bad)")
        }
    }

    /// Desktop's accept/refuse table.
    func testRelayRule() throws {
        XCTAssertNil(try SwarmStorage.validateRelay(nil))
        XCTAssertNil(try SwarmStorage.validateRelay(NSNull()))
        for good in ["wss://relay.example/chunks/stream", "wss://relay.example:8443/v1/chunks/stream",
                     "ws://127.0.0.1:1735/chunks/stream", "ws://localhost/chunks/stream"] {
            XCTAssertNotNil(try SwarmStorage.validateRelay(good), good)
        }
        for bad: Any in ["ws://relay.example/chunks/stream", "https://relay.example/chunks/stream",
                         "http://example.com/chunks/stream", "wss://relay.example", "wss://relay.example/other",
                         "wss://u:p@relay.example/chunks/stream", "wss://relay.example/chunks/stream?x=1",
                         "wss://relay.example/chunks/stream#f", 42, "not a url"] {
            XCTAssertThrowsError(try SwarmStorage.validateRelay(bad), "\(bad)") { error in
                XCTAssertEqual((error as? SwarmStorage.Failure)?.reason, "invalid_relay")
            }
        }
        XCTAssertEqual(SwarmStorage.relayHost("wss://Relay.Example:8443/v1/chunks/stream"), "Relay.Example:8443")
    }

    // MARK: - PostageStamp ABI

    func testSelectorsAreTheContractsOwn() {
        // keccak256("batches(bytes32)")[0..4] etc., as ethers encodes them.
        XCTAssertEqual(SwarmStorage.selector("batches(bytes32)"), "c81e25ab")
        XCTAssertEqual(SwarmStorage.selector("remainingBalance(bytes32)"), "d71ba7c4")
        XCTAssertEqual(SwarmStorage.selector("lastPrice()"), "053f14da")
        XCTAssertEqual(SwarmStorage.batchesCall(Self.batch), "0xc81e25ab" + Self.batch)
    }

    func testDecodeBatch() throws {
        let decoded = try XCTUnwrap(SwarmStorage.decodeBatch(Self.batchesAnswer(owner: Self.nodeWallet, depth: 18)))
        XCTAssertEqual(decoded, SwarmStorage.ChainBatch(owner: Self.nodeWallet, depth: 18, bucketDepth: 16, immutable: false))
        let missing = try XCTUnwrap(SwarmStorage.decodeBatch(Self.batchesAnswer(owner: "0x" + String(repeating: "0", count: 40))))
        XCTAssertNil(missing)
        XCTAssertNil(SwarmStorage.decodeBatch("0x1234"))
    }

    func testExpiryEstimate() {
        let now = Date(timeIntervalSince1970: 1_000)
        // 17280 blocks × 5 s = one day.
        XCTAssertEqual(SwarmStorage.expiresAt(remaining: 208_150 * 17_280, price: 208_150, now: now),
                       now.addingTimeInterval(86_400))
        XCTAssertNil(SwarmStorage.expiresAt(remaining: 0, price: 1, now: now))
        XCTAssertNil(SwarmStorage.expiresAt(remaining: 5, price: 0, now: now))
    }

    // MARK: - Status

    func testStatusReasons() {
        let now = Date(timeIntervalSince1970: 1_000)
        func stamp(_ id: String, usable: Bool, ttl: Int = 3600, utilization: Int = 0, extra: [String: Any] = [:]) -> [String: Any] {
            var s: [String: Any] = ["batchID": id, "usable": usable, "depth": 18, "bucketDepth": 16,
                                    "utilization": utilization, "batchTTL": ttl]
            s.merge(extra) { $1 }
            return s
        }
        let ids = (0..<6).map { String(repeating: String($0), count: 64) }
        let added = ids.map { (batchId: $0, relay: Optional("wss://r.example/chunks/stream")) }
        let stamps = [
            stamp(ids[0], usable: true, extra: ["stampedChunks": 10, "relay": "wss://new.example/chunks/stream"]),
            stamp(ids[1], usable: false, ttl: 0),
            stamp(ids[2], usable: false, utilization: 4),
            stamp(ids[3], usable: false, extra: ["propagating": true]),
            stamp(ids[4], usable: false),
        ]
        let result = SwarmStorage.status(added: added, stamps: stamps, owner: Self.nodeWallet, now: now)
        XCTAssertEqual(result.map(\.reason), [nil, "expired", "full", "propagating", "not-usable", "not-on-node"])
        XCTAssertEqual(result[0].usedBytes, 40_960)
        XCTAssertEqual(result[0].relay, "wss://new.example/chunks/stream", "the node's relay wins")
        XCTAssertEqual(result[4].relay, "wss://r.example/chunks/stream", "else the recorded one")
        XCTAssertEqual(result[0].expiresAt, now.addingTimeInterval(3600))
        XCTAssertNil(result[1].expiresAt)
        XCTAssertEqual(result[2].fullness, 1)
        XCTAssertEqual(result[0].capacityBytes, StampMath.effectiveBytes(forDepth: 18))
        XCTAssertEqual(result[5].capacityBytes, 0)
        let json = result[0].json
        XCTAssertEqual(json["batchId"] as? String, ids[0])
        XCTAssertEqual(json["owner"] as? String, Self.nodeWallet)
        XCTAssertEqual(json["usable"] as? Bool, true)
        XCTAssertTrue(json["reason"] is NSNull)
    }

    // MARK: - Ant's connect answers

    func testConnectAnswerMapping() {
        XCTAssertNil(SwarmStorage.failure(for: .adopted))
        let cases: [(SwarmStorage.ConnectAnswer, Int, String?)] = [
            (.status(403, ""), -32602, "not_batch_owner"),
            (.status(404, "batch not found"), -32602, "batch_not_found"),
            (.status(404, "Not Found"), 4900, "node-not-ready"),
            (.status(405, ""), 4900, "node-not-ready"),
            (.status(501, ""), 4900, "node-not-ready"),
            (.status(410, ""), -32602, "batch_expired"),
            (.status(400, "invalid relay url"), -32602, "invalid_relay"),
            (.status(400, "bad batch"), -32603, "internal_error"),
            (.status(503, ""), 4900, "node-not-ready"),
            (.status(502, "upstream"), -32603, "internal_error"),
            (.unreachable, 4900, "node-not-ready"),
        ]
        for (answer, code, reason) in cases {
            let failure = SwarmStorage.failure(for: answer)
            XCTAssertEqual(failure?.code, code, "\(answer)")
            XCTAssertEqual(failure?.reason, reason, "\(answer)")
            XCTAssertEqual(failure?.uncertain, false, "\(answer)")
        }
        let timedOut = SwarmStorage.failure(for: .noAnswer("timed out"))
        XCTAssertEqual(timedOut?.code, 4900)
        XCTAssertEqual(timedOut?.uncertain, true)
    }

    func testWalletScanGate() {
        XCTAssertTrue(SwarmStorage.walletScanFinished([:]))
        XCTAssertTrue(SwarmStorage.walletScanFinished(["walletScan": ["state": "done"]]))
        XCTAssertTrue(SwarmStorage.walletScanFinished(["walletScan": ["state": "confirming"]]))
        for state in ["pending", "scanning", "retrying", "weird"] {
            XCTAssertFalse(SwarmStorage.walletScanFinished(["walletScan": ["state": state]]), state)
        }
    }

    // MARK: - Service against stubs

    private func service(
        nodeAddress: String? = nodeWallet,
        owner: (String, Data)? = (nodeWallet, Data(repeating: 1, count: 32)),
        chain: [String: (String, Bool)] = [:],
        stamps: [[String: Any]] = [],
        health: [String: Any] = ["walletScan": ["state": "done"]]
    ) -> SwarmStorageService {
        SwarmStorageService(
            nodeAddress: {
                guard let nodeAddress else { throw BeeAPIClient.Error.notRunning }
                return nodeAddress
            },
            health: { health },
            stamps: { stamps },
            connect: { _, _ in .adopted },
            postageCall: { data in
                guard let answer = chain[data] else { throw BeeAPIClient.Error.timedOut }
                return answer
            },
            ownerKey: { owner },
            now: { Date(timeIntervalSince1970: 1_000) }
        )
    }

    static func word(_ hex: String) -> String {
        let body = hex.hasPrefix("0x") ? String(hex.dropFirst(2)) : hex
        return String(repeating: "0", count: 64 - body.count) + body.lowercased()
    }

    static func word(int value: Int) -> String { word(String(value, radix: 16)) }

    static func batchesAnswer(owner: String, depth: Int = 18) -> String {
        "0x" + word(owner) + word(int: depth) + word(int: 16) + word(int: 0) + word(int: 1_000_000) + word(int: 123)
    }

    static func chain(owner: String = nodeWallet, remaining: Int = 208_150 * 17_280 * 2, verified: Bool = true) -> [String: (String, Bool)] {
        [
            SwarmStorage.batchesCall(batch): (batchesAnswer(owner: owner), verified),
            SwarmStorage.remainingBalanceCall(batch): ("0x" + word(int: remaining), true),
            SwarmStorage.lastPriceCall: ("0x" + word(int: 208_150), true),
        ]
    }

    private func failure(_ body: () async throws -> Void) async -> SwarmStorage.Failure? {
        do {
            try await body()
            return nil
        } catch {
            return error as? SwarmStorage.Failure
        }
    }

    func testOwnerIsTheNodeWalletWhileAntStampsWithIt() async throws {
        let owner = try await service().owner()
        XCTAssertEqual(owner, Self.nodeWallet)
        let mismatch = await failure { _ = try await self.service(nodeAddress: Self.otherOwner).owner() }
        XCTAssertEqual(mismatch?.reason, "node-not-ready")
        XCTAssertEqual(mismatch?.message, SwarmStorage.nodeKeyMismatchMessage)
        let stopped = await failure { _ = try await self.service(nodeAddress: nil).owner() }
        XCTAssertEqual(stopped, .nodeStopped)
        let locked = await failure { _ = try await self.service(owner: nil).owner() }
        XCTAssertEqual(locked, .vaultLocked)
    }

    func testDescribeAddReadsTheBatch() async throws {
        let described = try await service(chain: Self.chain()).describeAdd(
            batchId: Self.batch, relay: "wss://r.example/chunks/stream", origin: "https://a.example", claimant: nil
        )
        XCTAssertEqual(described.owner, Self.nodeWallet)
        XCTAssertEqual(described.depth, 18)
        XCTAssertEqual(described.capacityBytes, StampMath.effectiveBytes(forDepth: 18))
        XCTAssertEqual(described.expiresAt, Date(timeIntervalSince1970: 1_000 + 2 * 86_400))
        XCTAssertEqual(described.relayHost, "r.example")
        XCTAssertTrue(described.verified)
        XCTAssertFalse(described.addedBefore)
        let unverified = try await service(chain: Self.chain(verified: false)).describeAdd(
            batchId: Self.batch, relay: nil, origin: "https://a.example", claimant: nil
        )
        XCTAssertFalse(unverified.verified)
    }

    func testDescribeAddRefusals() async {
        func reason(_ svc: SwarmStorageService, claimant: String? = nil) async -> String? {
            await failure {
                _ = try await svc.describeAdd(batchId: Self.batch, relay: nil, origin: "https://a.example", claimant: claimant)
            }?.reason
        }
        let missing = [SwarmStorage.batchesCall(Self.batch): (Self.batchesAnswer(owner: "0x0"), true)]
        let notFound = await reason(service(chain: missing))
        XCTAssertEqual(notFound, "batch_not_found")
        let otherOwner = await reason(service(chain: Self.chain(owner: Self.otherOwner)))
        XCTAssertEqual(otherOwner, "not_batch_owner")
        let expired = await reason(service(chain: Self.chain(remaining: 0)))
        XCTAssertEqual(expired, "batch_expired")
        let otherSite = await reason(service(chain: Self.chain()), claimant: "https://b.example")
        XCTAssertEqual(otherSite, "batch_in_use")
        let nodeHolds = await reason(service(chain: Self.chain(), stamps: [["batchID": Self.batch]]))
        XCTAssertEqual(nodeHolds, "batch_in_use", "the user's own batch, or one the node found")
        let scanning = await reason(service(chain: Self.chain(), health: ["walletScan": ["state": "scanning"]]))
        XCTAssertEqual(scanning, "node-not-ready")
        let chainDown = await reason(service())
        XCTAssertEqual(chainDown, "node-not-ready")
        // Key mismatch: no chain read at all.
        var reads = 0
        var svc = service(nodeAddress: Self.otherOwner, chain: Self.chain())
        let inner = svc.postageCall
        svc.postageCall = { reads += 1; return try await inner($0) }
        _ = await reason(svc)
        XCTAssertEqual(reads, 0)
    }

    func testOwnClaimIsAReAdd() async throws {
        // The node holds it (this origin added it): no /stamps refusal.
        let described = try await service(chain: Self.chain(), stamps: [["batchID": Self.batch]]).describeAdd(
            batchId: Self.batch, relay: nil, origin: "https://a.example", claimant: "https://a.example"
        )
        XCTAssertTrue(described.addedBefore)
    }

    // MARK: - Claim store

    private func claimFile() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("claims-\(UUID().uuidString).json")
    }

    func testClaimsPersistAndBelongToOneOrigin() async {
        let url = claimFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SwarmStorageClaimStore(fileURL: url)
        XCTAssertTrue(store.record(batchId: Self.batch, origin: "https://a.example", relay: "wss://r/chunks/stream"))
        XCTAssertFalse(store.record(batchId: Self.batch, origin: "https://b.example", relay: nil))
        XCTAssertTrue(store.record(batchId: Self.batch, origin: "https://a.example", relay: nil), "a re-add moves the relay")
        XCTAssertEqual(store.claimant(of: Self.batch), "https://a.example")
        XCTAssertEqual(store.fundedBy(batchId: "0x" + Self.batch.uppercased()), "https://a.example")
        XCTAssertEqual(store.count(of: "https://a.example"), 1)

        let reloaded = SwarmStorageClaimStore(fileURL: url)
        XCTAssertEqual(reloaded.claimant(of: Self.batch), "https://a.example")
        XCTAssertNil(reloaded.claims[Self.batch]?.relay)
        reloaded.remove(batchId: Self.batch, origin: "https://b.example")
        XCTAssertNotNil(reloaded.claimant(of: Self.batch), "only the claimant removes")
        reloaded.remove(batchId: Self.batch, origin: "https://a.example")
        XCTAssertNil(reloaded.claimant(of: Self.batch))
    }

    func testUnreadableClaimsFailClosed() async throws {
        let url = claimFile()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not json".utf8).write(to: url)
        let store = SwarmStorageClaimStore(fileURL: url)
        XCTAssertTrue(store.unreadable)
        XCTAssertEqual(store.claimant(of: Self.batch), SwarmStorageClaimStore.unknownClaimant)
        XCTAssertFalse(store.record(batchId: Self.batch, origin: "https://a.example", relay: nil))
        XCTAssertEqual(try Data(contentsOf: url), Data("not json".utf8), "never written over")
    }
}
