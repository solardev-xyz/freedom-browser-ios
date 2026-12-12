import XCTest
import web3
@testable import Freedom

@MainActor
final class SwarmBridgeTests: XCTestCase {
    private typealias Reason = SwarmRouter.ErrorPayload.Reason

    private var fixture: SwarmBridgeTestFixture!

    private let connectedOrigin = OriginIdentity.from(string: "https://app.uniswap.org")!
    /// No stable permission key (data:, about:, internal pages): refused.
    private let opaqueOrigin = OriginIdentity.from(string: "data:text/html,hi")!

    private let testOwner = String(repeating: "ab", count: 20)
    private let testTopic = String(repeating: "aa", count: 32)
    private let testManifestRef = String(repeating: "cd", count: 32)
    private let testContentRef = String(repeating: "11", count: 32)

    override func setUp() async throws {
        fixture = try await SwarmBridgeTestFixture()
    }

    override func tearDown() async throws {
        try await fixture.tearDownAsync()
        fixture = nil
    }

    // MARK: - helpers

    private func connect(_ origin: OriginIdentity? = nil) {
        fixture.permissionStore.grant(origin: (origin ?? connectedOrigin).key)
    }

    /// Sets a single usable batch with capacity for any reasonable
    /// test payload — the typical happy-path stamp setup.
    private func armUsableStamps() {
        fixture.stubs.stamps = [PostageBatch(
            batchID: String(repeating: "ee", count: 32),
            usable: true, usage: 0.1,
            effectiveBytes: 10_000_000, ttlSeconds: 86_400 * 30,
            isMutable: true, depth: 22, amount: "1000", label: nil
        )]
    }

    /// Base64 helper — `Data(s.utf8).base64EncodedString()` reads as
    /// noise inside a params dict.
    private func b64(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
    }

    /// Asserts a single `error` reply with the given code/reason.
    private func assertSingleError(
        code: Int, reason: String? = nil,
        file: StaticString = #file, line: UInt = #line
    ) throws {
        XCTAssertEqual(fixture.recorder.results.count, 0,
                       "unexpected success results", file: file, line: line)
        XCTAssertEqual(fixture.recorder.errors.count, 1,
                       "expected 1 error", file: file, line: line)
        let err = try XCTUnwrap(fixture.recorder.errors.first)
        XCTAssertEqual(err.dict["code"] as? Int, code, file: file, line: line)
        if let reason {
            let data = try XCTUnwrap(err.dict["data"] as? [String: Any],
                                      "missing data dict", file: file, line: line)
            XCTAssertEqual(data["reason"] as? String, reason, file: file, line: line)
        }
    }

    /// Inserts a feed record + identity for the connected origin so
    /// updateFeed / writeFeedEntry tests skip the create-feed prelude.
    private func grantConnectedFeedIdentity(name: String = "posts") {
        connect()
        fixture.feedStore.setFeedIdentity(origin: connectedOrigin.key, identityMode: .appScoped)
        fixture.permissionStore.grantFeeds(origin: connectedOrigin.key)
        fixture.feedStore.upsert(
            origin: connectedOrigin.key, name: name,
            topic: testTopic, owner: testOwner,
            manifestReference: testManifestRef
        )
    }

    // MARK: - swarm_requestAccess

    func testRequestAccessIneligibleOriginReturns4100() async throws {
        await fixture.dispatch(method: "swarm_requestAccess", origin: opaqueOrigin)
        try assertSingleError(code: 4100)
    }

    /// SWIP §"Origin Normalization" keys ipfs, ipns and rad roots, and
    /// desktop gates no scheme: these pages connect like any other.
    func testRequestAccessServesDwebAndPlainHttpOrigins() async throws {
        for raw in ["ipfs://QmABC/docs", "ipns://docs.example/guide", "rad://z3gqcJUoA1n9HaHKufZs5FCSGazv5/tree",
                    "http://plain.example.com/page"] {
            let origin = try XCTUnwrap(OriginIdentity.from(string: raw))
            fixture.recorder.reset()
            fixture.setNextDecision(.approved)
            await fixture.dispatch(method: "swarm_requestAccess", origin: origin)
            XCTAssertEqual(fixture.recorder.errors.count, 0, raw)
            let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any], raw)
            XCTAssertEqual(result["origin"] as? String, origin.key, raw)
            XCTAssertTrue(fixture.permissionStore.isConnected(origin.key), raw)
        }
    }

    func testRequestAccessConcurrentPendingReturnsResourceUnavailable() async throws {
        // Park a sentinel via a leaked continuation. Resolved at
        // end-of-test so the `withCheckedContinuation` Task finishes.
        fixture.host.onParked = nil  // disarm auto-resolve
        var leakedResolver: ApprovalResolver!
        let leakedTask: Task<ApprovalRequest.Decision, Never> = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<ApprovalRequest.Decision, Never>) in
                leakedResolver = ApprovalResolver(cont)
            }
        }
        await Task.yield()
        fixture.host.pendingSwarmApproval = ApprovalRequest(
            id: UUID(), origin: connectedOrigin,
            kind: .swarmConnect, resolver: leakedResolver
        )

        await fixture.dispatch(method: "swarm_requestAccess", origin: connectedOrigin, id: 2)
        try assertSingleError(code: -32002)

        fixture.host.pendingSwarmApproval?.decide(.denied)
        _ = await leakedTask.value
    }

    func testRequestAccessAlreadyConnectedSkipsSheet() async throws {
        connect()
        await fixture.dispatch(method: "swarm_requestAccess", origin: connectedOrigin)
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["connected"] as? Bool, true)
        XCTAssertEqual(result["origin"] as? String, connectedOrigin.key)
        XCTAssertEqual(result["capabilities"] as? [String], ["publish"])
        XCTAssertEqual(fixture.recorder.events.count, 0)  // no `connect` event
    }

    func testRequestAccessNewGrantApprovedEmitsConnectAndGrants() async throws {
        fixture.setNextDecision(.approved)
        await fixture.dispatch(method: "swarm_requestAccess", origin: connectedOrigin)
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["connected"] as? Bool, true)
        XCTAssertTrue(fixture.permissionStore.isConnected(connectedOrigin.key))
        XCTAssertEqual(fixture.recorder.events.count, 1)
        XCTAssertEqual(fixture.recorder.events.first?.name, "connect")
    }

    func testRequestAccessNewGrantDeniedReturns4001() async throws {
        fixture.setNextDecision(.denied)
        await fixture.dispatch(method: "swarm_requestAccess", origin: connectedOrigin)
        try assertSingleError(code: 4001)
        XCTAssertFalse(fixture.permissionStore.isConnected(connectedOrigin.key))
        XCTAssertEqual(fixture.recorder.events.count, 0)
    }

    // MARK: - swarm_publishData

    func testPublishDataNotConnectedReturns4100NotConnected() async throws {
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testPublishDataMissingDataReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishDataMissingContentTypeReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishDataPayloadTooLargeReturnsPayloadTooLarge() async throws {
        connect()
        // maxDataBytes default is 10 MiB; build a string exceeding that.
        let oversized = String(repeating: "x", count: 11 * 1024 * 1024)
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": oversized, "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.payloadTooLarge)
    }

    func testPublishDataNoUsableStampsReturns4900() async throws {
        connect()
        // No stamps queued → caps pass (no node-failure reason set), but
        // batch selection finds nothing and short-circuits with 4900.
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.noUsableStamps)
    }

    func testPublishDataNodeUltraLightReturns4900() async throws {
        connect()
        // Router caps gate fires before stamp selection.
        fixture.stubs.routerNodeReason = Reason.noUsableStamps
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.noUsableStamps)
    }

    func testPublishDataDeniedReturns4001() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    /// SWIP §"Encoding Conventions": `data` may be a Uint8Array or
    /// ArrayBuffer. The preload sends it base64 with a marker; the bytes
    /// reach the node unchanged (not as the base64 text).
    func testPublishDataAcceptsBinaryData() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        var capturedBody: Data?
        fixture.stubs.publishUpload = { _, body, _, _, _ in
            capturedBody = body
            let reply = try JSONSerialization.data(withJSONObject: ["reference": self.testManifestRef])
            return (reply, [:])
        }
        let bytes = Data([0x00, 0xff, 0x10, 0x80])
        await fixture.dispatch(
            method: "swarm_publishData",
            params: [
                "data": bytes.base64EncodedString(), "contentType": "application/octet-stream",
                SwarmBridge.binaryDataMarker: "base64",
            ],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertEqual(capturedBody, bytes)
    }

    func testPublishDataTextIsSentAsUTF8() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        var capturedBody: Data?
        fixture.stubs.publishUpload = { _, body, _, _, _ in
            capturedBody = body
            let reply = try JSONSerialization.data(withJSONObject: ["reference": self.testManifestRef])
            return (reply, [:])
        }
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "AQID", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        XCTAssertEqual(capturedBody, Data("AQID".utf8), "a string is text, not base64")
    }

    func testPublishDataMissingContentTypeSaysSo() async throws {
        connect()
        await fixture.dispatch(method: "swarm_publishData", params: ["data": "hi"], origin: connectedOrigin)
        try assertSingleError(code: -32602, reason: "missing_content_type")
    }

    /// SWIP: every -32602 carries a reason, `invalid_params` by default.
    func testAShapeErrorCarriesInvalidParams() async throws {
        connect()
        await fixture.dispatch(method: "swarm_publishData", params: ["contentType": "text/plain"], origin: connectedOrigin)
        try assertSingleError(code: -32602, reason: "invalid_params")
    }

    func testPayloadTooLargeCarriesLimitAndActual() async throws {
        connect()
        let limit = SwarmCapabilities.Limits.defaults.maxDataBytes
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": String(repeating: "x", count: limit + 1), "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.payloadTooLarge)
        let data = try XCTUnwrap(fixture.recorder.errors.first?.dict["data"] as? [String: Any])
        XCTAssertEqual(data["limit"] as? Int, limit)
        XCTAssertEqual(data["actual"] as? Int, limit + 1)
    }

    func testPublishFilesReasonsFollowTheSpec() async throws {
        connect()
        let file: (String) -> [String: Any] = { ["path": $0, "bytes": Data("x".utf8).base64EncodedString()] }
        let cases: [([String: Any], String, [String: AnyHashable])] = [
            (["files": []], "empty_files", [:]),
            (["files": [file("a.txt"), file("a.txt")]], "duplicate_path", ["path": "a.txt"]),
            (["files": [file("../x")]], "invalid_path", [:]),
            (["files": [file("a.txt")], "indexDocument": "b.html"], "invalid_index_document", [:]),
            (["files": (0...SwarmCapabilities.Limits.defaults.maxFileCount).map { file("f\($0)") }], "too_many_files",
             ["limit": SwarmCapabilities.Limits.defaults.maxFileCount,
              "actual": SwarmCapabilities.Limits.defaults.maxFileCount + 1]),
        ]
        for (index, (params, reason, extra)) in cases.enumerated() {
            fixture.recorder.reset()
            await fixture.dispatch(method: "swarm_publishFiles", params: params, origin: connectedOrigin, id: index + 1)
            try assertSingleError(code: -32602, reason: reason)
            let data = try XCTUnwrap(fixture.recorder.errors.first?.dict["data"] as? [String: Any])
            for (key, value) in extra {
                XCTAssertEqual(data[key] as? AnyHashable, value, "\(reason).\(key)")
            }
        }
    }

    func testUploadStatusForAnUnconnectedOriginIsNotConnected() async throws {
        fixture.tagOwnership.record(tag: 7, origin: connectedOrigin.key)
        await fixture.dispatch(method: "swarm_getUploadStatus", params: ["tagUid": 7], origin: connectedOrigin)
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testUploadStatusForAnotherOriginsTagIsAMismatch() async throws {
        connect()
        await fixture.dispatch(method: "swarm_getUploadStatus", params: ["tagUid": 7], origin: connectedOrigin)
        try assertSingleError(code: 4100, reason: "tag_ownership_mismatch")
    }

    func testPublishDataApprovedUploadsAndReplies() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        var capturedPath: String?
        var capturedContentType: String?
        var capturedHeaders: [String: String] = [:]
        fixture.stubs.publishUpload = { path, _, ct, headers, _ in
            capturedPath = path
            capturedContentType = ct
            capturedHeaders = headers
            let body = try JSONSerialization.data(
                withJSONObject: ["reference": self.testManifestRef]
            )
            return (body, ["swarm-tag": "42"])
        }
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain", "name": "greet.txt"],
            origin: connectedOrigin
        )
        XCTAssertEqual(capturedPath, "/bzz")
        XCTAssertEqual(capturedContentType, "text/plain")
        XCTAssertEqual(capturedHeaders["Swarm-Pin"], "true")
        XCTAssertEqual(capturedHeaders["Swarm-Deferred-Upload"], "true")
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["reference"] as? String, testManifestRef)
        XCTAssertEqual(result["bzzUrl"] as? String, "bzz://\(testManifestRef)")
        // Tag-ownership recorded for cross-origin defense.
        XCTAssertEqual(fixture.tagOwnership.owner(of: 42), connectedOrigin.key)
    }

    func testPublishDataAutoApproveSkipsSheet() async throws {
        connect()
        fixture.permissionStore.setAutoApprovePublish(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        // No setNextDecision — sheet must not show; XCTFail in onParked
        // would catch a stray park.
        fixture.stubs.publishUpload = { _, _, _, _, _ in
            let body = try JSONSerialization.data(
                withJSONObject: ["reference": self.testManifestRef]
            )
            return (body, [:])
        }
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertNotNil(fixture.recorder.results.first)
    }

    func testPublishDataBeeUnreachableReturns4900NodeStopped() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        fixture.stubs.publishUpload = { _, _, _, _, _ in
            throw BeeAPIClient.Error.notRunning
        }
        await fixture.dispatch(
            method: "swarm_publishData",
            params: ["data": "hi", "contentType": "text/plain"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.nodeStopped)
    }

    // MARK: - swarm_publishFiles

    private func file(_ path: String, bytes: Data = Data("hi".utf8)) -> [String: Any] {
        ["path": path, "bytes": bytes.base64EncodedString()]
    }

    func testPublishFilesEmptyArrayInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": []],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesDuplicatePathsInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": [file("a.txt"), file("a.txt")]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesLeadingSlashInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": [file("/foo.txt")]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesBackslashInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": [file("a\\b.txt")]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesControlCharInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": [file("a\u{01}b.txt")]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesDotSegmentInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": [file("./a.txt")]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesPathOver100UTF8BytesInvalid() async throws {
        connect()
        // 51 × 2-byte UTF-8 chars = 102 bytes — over the USTAR limit.
        let longPath = String(repeating: "é", count: 51)
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: ["files": [file(longPath)]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesIndexDocumentNotInFilesInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: [
                "files": [file("a.txt")],
                "indexDocument": "missing.txt",
            ],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testPublishFilesApprovedUploadsAndReplies() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        var capturedHeaders: [String: String] = [:]
        var capturedContentType: String?
        fixture.stubs.publishUpload = { _, _, ct, headers, _ in
            capturedContentType = ct
            capturedHeaders = headers
            let body = try JSONSerialization.data(
                withJSONObject: ["reference": self.testManifestRef]
            )
            return (body, ["swarm-tag": "7"])
        }
        await fixture.dispatch(
            method: "swarm_publishFiles",
            params: [
                "files": [file("index.html"), file("a.txt")],
                "indexDocument": "index.html",
            ],
            origin: connectedOrigin
        )
        XCTAssertEqual(capturedContentType, "application/x-tar")
        XCTAssertEqual(capturedHeaders["Swarm-Collection"], "true")
        XCTAssertEqual(capturedHeaders["Swarm-Index-Document"], "index.html")
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["reference"] as? String, testManifestRef)
        XCTAssertEqual(result["tagUid"] as? Int, 7)
    }

    // MARK: - swarm_getUploadStatus

    func testGetUploadStatusIneligibleOriginReturns4100() async throws {
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": 42],
            origin: opaqueOrigin
        )
        try assertSingleError(code: 4100)
    }

    func testGetUploadStatusInvalidTagUidNonIntReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": "not-an-int"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testGetUploadStatusNegativeTagUidReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": -5],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testGetUploadStatusUnownedTagReturns4100() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": 42],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100)
    }

    func testGetUploadStatusBee404ForgetsTagAndReturns4100() async throws {
        connect()
        fixture.tagOwnership.record(tag: 42, origin: connectedOrigin.key)
        fixture.stubs.getTag = { _ in throw BeeAPIClient.Error.notFound }
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": 42],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100)
        // Bee evicted the tag; bridge drops the local record so the next
        // call short-circuits without bee round-trip.
        XCTAssertNil(fixture.tagOwnership.owner(of: 42))
    }

    func testGetUploadStatusBeeUnreachableReturns4900() async throws {
        connect()
        fixture.tagOwnership.record(tag: 42, origin: connectedOrigin.key)
        fixture.stubs.getTag = { _ in throw BeeAPIClient.Error.notRunning }
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": 42],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.nodeStopped)
    }

    func testGetUploadStatusHappyPathReturnsAllFields() async throws {
        connect()
        fixture.tagOwnership.record(tag: 42, origin: connectedOrigin.key)
        fixture.stubs.getTag = { _ in
            BeeAPIClient.TagResponse(
                uid: 42, split: 10, seen: 5, stored: 7, sent: 3, synced: 2
            )
        }
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": 42],
            origin: connectedOrigin
        )
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["tagUid"] as? Int, 42)
        XCTAssertEqual(result["split"] as? Int, 10)
        XCTAssertEqual(result["seen"] as? Int, 5)
        XCTAssertEqual(result["stored"] as? Int, 7)
        XCTAssertEqual(result["sent"] as? Int, 3)
        XCTAssertEqual(result["synced"] as? Int, 2)
        XCTAssertEqual(result["progress"] as? Int, 30)  // 3/10
        XCTAssertEqual(result["done"] as? Bool, false)
        // Not done → ownership preserved.
        XCTAssertEqual(fixture.tagOwnership.owner(of: 42), connectedOrigin.key)
    }

    /// SWIP: `progress` counts chunks sent, `done` waits until every chunk
    /// is synced or was already there, so progress can reach 100 first.
    func testGetUploadStatusAllSentIsNotYetDone() async throws {
        connect()
        fixture.tagOwnership.record(tag: 42, origin: connectedOrigin.key)
        fixture.stubs.getTag = { _ in
            BeeAPIClient.TagResponse(uid: 42, split: 10, seen: 2, stored: 10, sent: 10, synced: 5)
        }
        await fixture.dispatch(method: "swarm_getUploadStatus", params: ["tagUid": 42], origin: connectedOrigin)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["progress"] as? Int, 100)
        XCTAssertEqual(result["done"] as? Bool, false)
        XCTAssertEqual(fixture.tagOwnership.owner(of: 42), connectedOrigin.key, "not done: still tracked")
    }

    func testGetUploadStatusDoneTagDropsOwnership() async throws {
        connect()
        fixture.tagOwnership.record(tag: 42, origin: connectedOrigin.key)
        fixture.stubs.getTag = { _ in
            BeeAPIClient.TagResponse(
                uid: 42, split: 10, seen: 10, stored: 10, sent: 10, synced: 10
            )
        }
        await fixture.dispatch(
            method: "swarm_getUploadStatus",
            params: ["tagUid": 42],
            origin: connectedOrigin
        )
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["done"] as? Bool, true)
        XCTAssertNil(fixture.tagOwnership.owner(of: 42))
    }

    // MARK: - swarm_createFeed

    func testCreateFeedNotConnectedReturns4100NotConnected() async throws {
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "posts"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testCreateFeedEmptyNameReturnsInvalidFeedName() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": ""],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.invalidFeedName)
    }

    func testCreateFeedNameWithSlashInvalid() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "a/b"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.invalidFeedName)
    }

    func testCreateFeedNameTooLongInvalid() async throws {
        connect()
        let longName = String(repeating: "a", count: 65)
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": longName],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.invalidFeedName)
    }

    func testCreateFeedIdempotentRecreateNoSheet() async throws {
        grantConnectedFeedIdentity(name: "posts")
        // No setNextDecision queued and no createFeedManifest stub —
        // either being touched would XCTFail in the fixture defaults.
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "posts"],
            origin: connectedOrigin
        )
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["feedId"] as? String, "posts")
        XCTAssertEqual(result["topic"] as? String, testTopic)
        // SWIP owner wire format — EIP-55 checksummed 0x, normalized
        // from the internally-stored unprefixed lowercase form.
        XCTAssertEqual(result["owner"] as? String, Hex.checksummed(testOwner))
        XCTAssertEqual(result["manifestReference"] as? String, testManifestRef)
        XCTAssertEqual(result["identityMode"] as? String, "app-scoped")
    }

    func testCreateFeedFirstGrantDeniedReturns4001() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "posts"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
        XCTAssertNil(fixture.feedStore.feedIdentity(origin: connectedOrigin.key))
    }

    func testCreateFeedFirstGrantApprovedAppScopedPersistsAndCallsBee() async throws {
        connect()
        armUsableStamps()
        // Sheet's approve() writes the SwarmFeedIdentity row before
        // resolving the continuation — model that as a side-effect.
        let feedStore = fixture.feedStore
        let connectedKey = connectedOrigin.key
        fixture.setNextDecision(.approved) { _ in
            feedStore.setFeedIdentity(origin: connectedKey, identityMode: .appScoped)
        }
        var capturedOwner: String?
        var capturedTopic: String?
        fixture.stubs.createFeedManifest = { owner, topic, _ in
            capturedOwner = owner
            capturedTopic = topic
            return self.testManifestRef
        }
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "posts"],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertNotNil(capturedOwner, "createFeedManifest should be called")
        XCTAssertNotNil(capturedTopic)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["feedId"] as? String, "posts")
        XCTAssertEqual(result["identityMode"] as? String, "app-scoped")
        XCTAssertNotNil(fixture.feedStore.lookup(origin: connectedKey, name: "posts"))
        let identity = try XCTUnwrap(fixture.feedStore.feedIdentity(origin: connectedKey))
        // SWIP recipe: the origin's first app-scoped identity, and the
        // feed's owner is that recipe key's address.
        XCTAssertEqual(identity.recipeIndex, 0)
        let recipeKey = try fixture.vault.signingKey(
            at: .appScopedPublisherKey(permissionKey: connectedKey, n: 0)
        ).privateKey
        let recipeOwner = try FeedSigner.ownerAddressBytes(privateKey: recipeKey).web3.hexString.web3.noHexPrefix
        XCTAssertEqual(capturedOwner?.lowercased(), recipeOwner.lowercased())
    }

    func testCreateFeedSubsequentGrantAutoApproveSkipsSheet() async throws {
        grantConnectedFeedIdentity(name: "existing")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.stubs.createFeedManifest = { _, _, _ in self.testManifestRef }
        // No setNextDecision — sheet must not show.
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "another-feed"],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertNotNil(fixture.feedStore.lookup(origin: connectedOrigin.key, name: "another-feed"))
    }

    func testCreateFeedBeeUnreachableReturns4900() async throws {
        grantConnectedFeedIdentity(name: "existing")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.stubs.createFeedManifest = { _, _, _ in
            throw BeeAPIClient.Error.notRunning
        }
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "new-feed"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.nodeStopped)
    }

    // MARK: - swarm_updateFeed

    func testUpdateFeedNotConnectedReturns4100NotConnected() async throws {
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testUpdateFeedInvalidFeedIdReturnsInvalidFeedName() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.invalidFeedName)
    }

    func testUpdateFeedInvalidReferenceReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": "not-hex"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testUpdateFeedFeedNotFoundReturnsFeedNotFound() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "ghost", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.feedNotFound)
    }

    func testUpdateFeedAutoApproveCallsBeeAndUpdatesStore() async throws {
        grantConnectedFeedIdentity(name: "posts")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.stubs.nextWriteIndex = { _, _ in
            0  // empty feed → next index = 0
        }
        var capturedOwner: String?
        fixture.stubs.uploadSOC = { o, _, _, _, _ in
            capturedOwner = o
            return (reference: self.testManifestRef, tagUid: 13)
        }
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": testContentRef],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertEqual(capturedOwner, testOwner)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["feedId"] as? String, "posts")
        XCTAssertEqual(result["reference"] as? String, testContentRef)
        XCTAssertEqual(result["index"] as? Int, 0)
        XCTAssertEqual(fixture.tagOwnership.owner(of: 13), connectedOrigin.key)
        let record = try XCTUnwrap(fixture.feedStore.lookup(origin: connectedOrigin.key, name: "posts"))
        XCTAssertEqual(record.lastReference, testContentRef)
    }

    func testUpdateFeedDeniedReturns4001() async throws {
        grantConnectedFeedIdentity(name: "posts")
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    func testUpdateFeedBeeUnreachableReturns4900() async throws {
        grantConnectedFeedIdentity(name: "posts")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.stubs.nextWriteIndex = { _, _ in
            throw BeeAPIClient.Error.notRunning
        }
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.nodeStopped)
    }

    // MARK: - swarm_writeFeedEntry

    func testWriteFeedEntryNotConnectedReturns4100() async throws {
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "posts", "data": b64("hi")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testWriteFeedEntryInvalidNameReturnsInvalidFeedName() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "", "data": b64("hi")],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.invalidFeedName)
    }

    func testWriteFeedEntryEmptyDataReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "posts", "data": ""],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testWriteFeedEntryNonBase64DataReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "posts", "data": "!!!not-base64!!!"],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testWriteFeedEntryPayloadTooLargeReturnsPayloadTooLarge() async throws {
        connect()
        // maxDataBytes is 10 MiB; build a base64-encoded payload whose
        // decoded size clearly exceeds it. Mirrors the publishData
        // payload-too-large test.
        let oversized = Data(repeating: 0x61, count: 11 * 1024 * 1024)
            .base64EncodedString()
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "posts", "data": oversized],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.payloadTooLarge)
    }

    func testWriteFeedEntryNegativeIndexReturnsInvalidParams() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: [
                "name": "posts",
                "data": b64("hi"),
                "index": -1,
            ],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602)
    }

    func testWriteFeedEntryFeedNotFoundReturnsFeedNotFound() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "ghost", "data": b64("hi")],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.feedNotFound)
    }

    func testWriteFeedEntryAutoApproveAppendsAtNextIndex() async throws {
        grantConnectedFeedIdentity(name: "log")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.stubs.nextWriteIndex = { _, _ in
            4
        }
        fixture.stubs.uploadSOC = { _, _, _, _, _ in
            (reference: self.testManifestRef, tagUid: 99)
        }
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "log", "data": b64("entry")],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["index"] as? Int, 4)
        XCTAssertEqual(fixture.tagOwnership.owner(of: 99), connectedOrigin.key)
    }

    func testWriteFeedEntryExplicitIndexCollisionReturnsIndexAlreadyExists() async throws {
        grantConnectedFeedIdentity(name: "log")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        // Explicit-index path probes via getChunk; non-empty response =
        // collision → indexAlreadyExists from the service.
        fixture.stubs.getChunk = { _ in Data(repeating: 0xff, count: 105) }
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: [
                "name": "log",
                "data": b64("entry"),
                "index": 5,
            ],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.indexAlreadyExists)
    }

    func testWriteFeedEntryDeniedReturns4001() async throws {
        grantConnectedFeedIdentity(name: "log")
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "log", "data": b64("entry")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    // MARK: - Auto-approve must yield to the sheet when the vault is locked

    /// Regression: fresh-launch wallet-locked + auto-approve granted →
    /// bridge previously fast-path approved, then `signingKey(...)`
    /// threw `notUnlocked` and we returned a generic internal error
    /// instead of giving the user a chance to unlock. Asserting via the
    /// 4001-after-denied edge: if auto-approve had silently fired we'd
    /// have seen an internal error instead.
    func testCreateFeedAutoApproveButLockedVaultShowsSheet() async throws {
        grantConnectedFeedIdentity(name: "existing")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.vault.lock()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_createFeed",
            params: ["name": "another"],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    func testUpdateFeedAutoApproveButLockedVaultShowsSheet() async throws {
        grantConnectedFeedIdentity(name: "posts")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.vault.lock()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    func testWriteFeedEntryAutoApproveButLockedVaultShowsSheet() async throws {
        grantConnectedFeedIdentity(name: "log")
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.vault.lock()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_writeFeedEntry",
            params: ["name": "log", "data": b64("entry")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    // MARK: - Feed grant and signing tier (SWIP §"Permission Tiers")

    /// SWIP §"Permission Lifecycle" 5: disconnecting revokes every tier
    /// grant. The identity survives, so reconnecting prompts once for the
    /// feed grant (no identity picker) and signs with the same key.
    func testDisconnectRevokesTheFeedGrantButKeepsTheIdentity() async throws {
        grantConnectedFeedIdentity()
        fixture.permissionStore.revoke(origin: connectedOrigin.key)
        XCTAssertNotNil(fixture.feedStore.feedIdentity(origin: connectedOrigin.key))
        connect()
        XCTAssertFalse(fixture.permissionStore.hasFeedGrant(connectedOrigin.key))

        var parked: ApprovalRequest.Kind?
        fixture.setNextDecision(.approved, sideEffect: { parked = $0.kind })
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin)
        guard case .swarmFeedAccess(let details) = parked else { return XCTFail("expected the feed sheet") }
        XCTAssertFalse(details.isFirstGrant, "the identity is kept: no picker")
        XCTAssertTrue(fixture.permissionStore.hasFeedGrant(connectedOrigin.key))
        XCTAssertEqual(fixture.recorder.results.count, 1)

        // Granted again: no further prompt.
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin, id: 2)
        XCTAssertEqual(fixture.recorder.results.count, 2)
    }

    /// Feeds auto-approve no longer covers signing: a SOC write prompts.
    func testFeedsAutoApproveDoesNotSign() async throws {
        grantConnectedFeedIdentity()
        fixture.permissionStore.setAutoApproveFeeds(origin: connectedOrigin.key, enabled: true)
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_writeSingleOwnerChunk",
            params: ["identifier": String(repeating: "ab", count: 32), "data": b64("x")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    func testSigningAutoApproveSkipsTheSigningPrompt() async throws {
        grantConnectedFeedIdentity()
        fixture.permissionStore.setAutoApproveSigning(origin: connectedOrigin.key, enabled: true)
        // No decision queued: a prompt would fail the test. With no
        // stamps the write then stops at batch selection.
        await fixture.dispatch(
            method: "swarm_writeSingleOwnerChunk",
            params: ["identifier": String(repeating: "ab", count: 32), "data": b64("x")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.noUsableStamps)
    }

    func testSigningAutoApproveDoesNotWriteFeeds() async throws {
        grantConnectedFeedIdentity(name: "posts")
        fixture.permissionStore.setAutoApproveSigning(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_updateFeed",
            params: ["feedId": "posts", "reference": testContentRef],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    // MARK: - Node coming up (SWIP §"4900 reasons")

    /// A call made while the node is starting or being restarted waits for
    /// it, instead of failing with node-stopped.
    func testACallWaitsForANodeThatIsComingUp() async throws {
        fixture.stubs.nodePhase = .comingUp
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            self.fixture.stubs.nodePhase = .ready
        }
        await fixture.dispatch(
            method: "swarm_readChunk",
            params: ["reference": String(repeating: "ab", count: 32)],
            origin: connectedOrigin
        )
        // Went through to the (stubbed) node: no chunk there.
        try assertSingleError(code: -32602, reason: "chunk_not_found")
    }

    func testACallStillWaitingWhenTheHoldEndsIsNodeNotReady() async throws {
        fixture.stubs.nodePhase = .comingUp
        await fixture.dispatch(
            method: "swarm_readChunk",
            params: ["reference": String(repeating: "ab", count: 32)],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4900, reason: Reason.nodeNotReady)
    }

    /// getCapabilities, and methods that don't touch the node, answer at once.
    func testCapabilitiesAndLocalMethodsDontWait() async throws {
        fixture.stubs.nodePhase = .comingUp
        let started = Date()
        await fixture.dispatch(method: "swarm_getCapabilities", origin: connectedOrigin)
        await fixture.dispatch(method: "swarm_listFeeds", origin: connectedOrigin, id: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.3)
        XCTAssertEqual(fixture.recorder.results.count, 2)
    }

    /// A node that is off is not waited for: the call fails as it would.
    func testAnOffNodeIsNotWaitedFor() async throws {
        fixture.stubs.nodePhase = .off
        let started = Date()
        await fixture.dispatch(
            method: "swarm_readChunk",
            params: ["reference": String(repeating: "ab", count: 32)],
            origin: connectedOrigin
        )
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.3)
    }

    // MARK: - Encryption key (SWIP encryption-key extension)

    private let generatorKey = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"

    func testCapabilitiesAdvertiseTheEncryptionKey() async throws {
        await fixture.dispatch(method: "swarm_getCapabilities", origin: connectedOrigin)
        let dict = try XCTUnwrap(fixture.recorder.results.last?.value as? [String: Any])
        XCTAssertTrue((dict["features"] as? [String])?.contains("encryption-key") ?? false)
        XCTAssertEqual((dict["limits"] as? [String: Any])?["maxSharedSecretKeys"] as? Int, 256)
    }

    func testTheFirstEncryptionKeyCallAcquiresTheGrantAndTheKeyIsStable() async throws {
        connect()
        var parked: ApprovalRequest.Kind?
        fixture.setNextDecision(.approved, sideEffect: { [fixture, connectedOrigin] request in
            parked = request.kind
            fixture!.feedStore.setFeedIdentity(origin: connectedOrigin.key, identityMode: .appScoped)
        })
        await fixture.dispatch(method: "swarm_getEncryptionKey", origin: connectedOrigin)
        guard case .swarmFeedAccess(let details) = parked, case .encryptionKey(nil) = details.scope else {
            return XCTFail("expected the encryption-key sheet, got \(String(describing: parked))")
        }
        let first = try XCTUnwrap(fixture.recorder.results.last?.value as? [String: Any])
        XCTAssertEqual(first["curve"] as? String, "secp256k1")
        let publicKey = try XCTUnwrap(first["publicKey"] as? String)
        XCTAssertEqual(publicKey.count, 66)
        let expected = try SwarmEncryptionKey.publicKeyHex(
            privateKey: fixture.vault.signingKey(at: .siteEncryptionKey(permissionKey: connectedOrigin.key)).privateKey
        )
        XCTAssertEqual(publicKey, expected)

        // Granted: no second prompt, same key.
        await fixture.dispatch(method: "swarm_getEncryptionKey", origin: connectedOrigin, id: 2)
        XCTAssertEqual((fixture.recorder.results.last?.value as? [String: Any])?["publicKey"] as? String, publicKey)
    }

    /// Keys are checked before any prompt (no decision is queued: a prompt
    /// would fail the test), and one bad key refuses the call.
    func testAnInvalidPublicKeyIsRefusedBeforeAnyPrompt() async throws {
        grantConnectedFeedIdentity()
        await fixture.dispatch(
            method: "swarm_deriveSharedSecrets",
            params: ["publicKeys": [generatorKey, "02" + String(repeating: "00", count: 32)]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: "invalid_public_key")
        let data = try XCTUnwrap(fixture.recorder.errors.first?.dict["data"] as? [String: Any])
        XCTAssertEqual(data["index"] as? Int, 1)
    }

    func testTooManyPublicKeysIsPayloadTooLarge() async throws {
        grantConnectedFeedIdentity()
        await fixture.dispatch(
            method: "swarm_deriveSharedSecrets",
            params: ["publicKeys": Array(repeating: generatorKey, count: 257)],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.payloadTooLarge)
        let data = try XCTUnwrap(fixture.recorder.errors.first?.dict["data"] as? [String: Any])
        XCTAssertEqual(data["limit"] as? Int, 256)
        XCTAssertEqual(data["actual"] as? Int, 257)
    }

    func testAMissingKeyListIsInvalidPublicKey() async throws {
        grantConnectedFeedIdentity()
        await fixture.dispatch(method: "swarm_deriveSharedSecrets", params: ["publicKeys": []], origin: connectedOrigin)
        try assertSingleError(code: -32602, reason: "invalid_public_key")
    }

    /// One prompt per call (signing tier) unless signing is auto-approved;
    /// ECDH with G gives the x of the site's own public key.
    func testDerivingSharedSecretsPromptsUnlessSigningIsAutoApproved() async throws {
        grantConnectedFeedIdentity()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_deriveSharedSecrets", params: ["publicKeys": [generatorKey]], origin: connectedOrigin
        )
        try assertSingleError(code: 4001)

        fixture.permissionStore.setAutoApproveSigning(origin: connectedOrigin.key, enabled: true)
        await fixture.dispatch(
            method: "swarm_deriveSharedSecrets", params: ["publicKeys": [generatorKey]], origin: connectedOrigin, id: 2
        )
        let secrets = try XCTUnwrap((fixture.recorder.results.last?.value as? [String: Any])?["sharedSecrets"] as? [String])
        let publicKey = try SwarmEncryptionKey.publicKeyHex(
            privateKey: fixture.vault.signingKey(at: .siteEncryptionKey(permissionKey: connectedOrigin.key)).privateKey
        )
        XCTAssertEqual(secrets, [String(publicKey.dropFirst(2))])
    }

    // MARK: - Events (SWIP §"Standard Events")

    func testRevokingSendsDisconnectToTheOriginsPage() async throws {
        fixture.host.displayURL = URL(string: "https://app.uniswap.org/swap")
        connect()
        fixture.permissionStore.revoke(origin: connectedOrigin.key)
        XCTAssertEqual(fixture.recorder.events.map(\.name), ["disconnect"])
        XCTAssertEqual((fixture.recorder.events.first?.data as? [String: String])?["origin"], connectedOrigin.key)
    }

    func testRevokingAnotherOriginSendsNothing() async throws {
        fixture.host.displayURL = URL(string: "https://other.example/")
        connect()
        fixture.permissionStore.revoke(origin: connectedOrigin.key)
        XCTAssertTrue(fixture.recorder.events.isEmpty)
    }

    // MARK: - swarm_publishChunk

    private let testChunkRef = String(repeating: "77", count: 32)

    func testPublishChunkRequiresConnection() async throws {
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": b64("hello")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testPublishChunkRejectsOversizedPayload() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": Data(count: 4097).base64EncodedString()],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.payloadTooLarge)
    }

    func testPublishChunkRejectsUnknownOption() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": b64("hello"), "options": ["pin": false]],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.unsupportedOption)
    }

    func testPublishChunkRejectsInvalidSpan() async throws {
        connect()
        for badSpan: Any in [-1, "not-a-number", 4096.5] {
            await fixture.dispatch(
                method: "swarm_publishChunk",
                params: ["data": b64("hello"), "span": badSpan],
                origin: connectedOrigin
            )
        }
        XCTAssertEqual(fixture.recorder.errors.count, 3)
        for err in fixture.recorder.errors {
            XCTAssertEqual(err.dict["code"] as? Int, -32602)
            let data = try XCTUnwrap(err.dict["data"] as? [String: Any])
            XCTAssertEqual(data["reason"] as? String, Reason.invalidSpan)
        }
    }

    func testPublishChunkApprovedUploadsAndReturnsReference() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        var uploadedBody: Data?
        fixture.stubs.uploadChunk = { body, _ in
            uploadedBody = body
            return (reference: self.testChunkRef, tagUid: 42)
        }
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": b64("hello")],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["reference"] as? String, testChunkRef)
        // Body is span_8LE || payload.
        XCTAssertEqual(uploadedBody, SwarmChunkCodec.spanBytes(5) + Data("hello".utf8))
        // Tag recorded for cross-origin getUploadStatus defense.
        XCTAssertEqual(fixture.tagOwnership.owner(of: 42), connectedOrigin.key)
    }

    func testPublishChunkExplicitSpanCommitsToSpanField() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.approved)
        var uploadedBody: Data?
        fixture.stubs.uploadChunk = { body, _ in
            uploadedBody = body
            return (reference: self.testChunkRef, tagUid: nil)
        }
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": b64("hello"), "span": 9000],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertEqual(uploadedBody?.prefix(8), SwarmChunkCodec.spanBytes(9000))
    }

    func testPublishChunkDeniedReturns4001() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": b64("hello")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
    }

    func testPublishChunkAutoApproveSkipsSheet() async throws {
        connect()
        fixture.permissionStore.setAutoApprovePublish(origin: connectedOrigin.key, enabled: true)
        armUsableStamps()
        // No setNextDecision — parking would XCTFail in the fixture.
        fixture.stubs.uploadChunk = { _, _ in (reference: self.testChunkRef, tagUid: nil) }
        await fixture.dispatch(
            method: "swarm_publishChunk",
            params: ["data": b64("hello")],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertEqual(fixture.recorder.results.count, 1)
    }

    // MARK: - swarm_writeSingleOwnerChunk

    private var testIdentifier: String { String(repeating: "42", count: 32) }

    func testWriteSOCRequiresConnection() async throws {
        await fixture.dispatch(
            method: "swarm_writeSingleOwnerChunk",
            params: ["identifier": testIdentifier, "data": b64("hello")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testWriteSOCRejectsBadIdentifier() async throws {
        connect()
        await fixture.dispatch(
            method: "swarm_writeSingleOwnerChunk",
            params: ["identifier": "xyz", "data": b64("hello")],
            origin: connectedOrigin
        )
        try assertSingleError(code: -32602, reason: Reason.invalidIdentifier)
    }

    func testWriteSOCFirstGrantApprovedSignsAndUploads() async throws {
        connect()
        armUsableStamps()
        // First grant — sheet writes the identity row before resolving
        // (same contract as createFeed's first grant).
        let feedStore = fixture.feedStore
        let connectedKey = connectedOrigin.key
        fixture.setNextDecision(.approved) { _ in
            feedStore.setFeedIdentity(origin: connectedKey, identityMode: .appScoped)
        }
        var captured: (owner: String, identifier: String, sig: String, body: Data)?
        fixture.stubs.chunkUploadSOC = { owner, identifier, sig, body, _ in
            captured = (owner, identifier, sig, body)
            return (reference: self.testChunkRef, tagUid: nil)
        }
        await fixture.dispatch(
            method: "swarm_writeSingleOwnerChunk",
            params: ["identifier": testIdentifier, "data": b64("hello")],
            origin: connectedOrigin
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["reference"] as? String, testChunkRef)
        XCTAssertEqual(result["identifier"] as? String, testIdentifier)
        let capturedUpload = try XCTUnwrap(captured)
        XCTAssertEqual(capturedUpload.identifier, testIdentifier)
        // Reply owner is the checksummed form of the upload-path owner.
        XCTAssertEqual(result["owner"] as? String, Hex.checksummed(capturedUpload.owner))
        XCTAssertEqual(capturedUpload.body, SwarmChunkCodec.spanBytes(5) + Data("hello".utf8))
        XCTAssertEqual(Data(hex: capturedUpload.sig)?.count, 65)
    }

    func testWriteSOCDeniedReturns4001AndNoIdentity() async throws {
        connect()
        armUsableStamps()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(
            method: "swarm_writeSingleOwnerChunk",
            params: ["identifier": testIdentifier, "data": b64("hello")],
            origin: connectedOrigin
        )
        try assertSingleError(code: 4001)
        XCTAssertNil(fixture.feedStore.feedIdentity(origin: connectedOrigin.key))
    }

    // MARK: - swarm_getSigningIdentity

    func testGetSigningIdentityRequiresConnection() async throws {
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin)
        try assertSingleError(code: 4100, reason: Reason.notConnectedGrant)
    }

    func testGetSigningIdentityFirstGrantApprovedReturnsOwner() async throws {
        connect()
        let feedStore = fixture.feedStore
        let connectedKey = connectedOrigin.key
        fixture.setNextDecision(.approved) { _ in
            feedStore.setFeedIdentity(origin: connectedKey, identityMode: .appScoped)
        }
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin)
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        let owner = try XCTUnwrap(result["owner"] as? String)
        XCTAssertTrue(owner.hasPrefix("0x"))
        XCTAssertEqual(owner.count, 42)
        XCTAssertEqual(owner, Hex.checksummed(owner))
        XCTAssertEqual(result["identityMode"] as? String, "app-scoped")
    }

    func testGetSigningIdentityGrantedReturnsWithoutPrompting() async throws {
        // SWIP: once feed-permission exists the method MUST return
        // immediately — no setNextDecision queued, parking would
        // XCTFail in the fixture.
        connect()
        fixture.feedStore.setFeedIdentity(origin: connectedOrigin.key, identityMode: .appScoped)
        fixture.permissionStore.grantFeeds(origin: connectedOrigin.key)
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin)
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        XCTAssertEqual(fixture.recorder.results.count, 1)
    }

    func testGetSigningIdentityMatchesCreateFeedOwner() async throws {
        // SWIP: the returned owner MUST equal the owner createFeed
        // reports for this origin.
        connect()
        armUsableStamps()
        let feedStore = fixture.feedStore
        let connectedKey = connectedOrigin.key
        fixture.setNextDecision(.approved) { _ in
            feedStore.setFeedIdentity(origin: connectedKey, identityMode: .appScoped)
        }
        fixture.stubs.createFeedManifest = { _, _, _ in self.testManifestRef }
        await fixture.dispatch(
            method: "swarm_createFeed", params: ["name": "posts"],
            origin: connectedOrigin
        )
        let createResult = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        await fixture.dispatch(
            method: "swarm_getSigningIdentity", origin: connectedOrigin, id: 2
        )
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let identityResult = try XCTUnwrap(fixture.recorder.results.last?.value as? [String: Any])
        XCTAssertEqual(
            identityResult["owner"] as? String,
            createResult["owner"] as? String
        )
    }

    func testGetSigningIdentityDeniedReturns4001() async throws {
        connect()
        fixture.setNextDecision(.denied)
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin)
        try assertSingleError(code: 4001)
    }

    func testGetSigningIdentityLockedVaultFallsBackToFeedRecordOwner() async throws {
        // Grant + an existing feed record: the owner is already public
        // via listFeeds, so a locked vault must not force a prompt.
        grantConnectedFeedIdentity(name: "posts")
        fixture.vault.lock()
        await fixture.dispatch(method: "swarm_getSigningIdentity", origin: connectedOrigin)
        XCTAssertEqual(fixture.recorder.errors.count, 0)
        let result = try XCTUnwrap(fixture.recorder.results.first?.value as? [String: Any])
        XCTAssertEqual(result["owner"] as? String, Hex.checksummed(testOwner))
    }
}
