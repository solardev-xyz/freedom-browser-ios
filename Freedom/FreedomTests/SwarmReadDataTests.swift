import XCTest
@testable import Freedom

/// SWIP §"swarm_readData": a verified whole-blob read, sized from its
/// root before anything more is downloaded.
@MainActor
final class SwarmReadDataTests: XCTestCase {
    private let origin = OriginIdentity.from(string: "https://reader.example")!

    /// A content-addressed chunk with the given span: its reference and the
    /// bytes `GET /chunks` returns (`span ‖ payload`).
    private func chunk(span: UInt64, payload: Data) throws -> (reference: String, raw: Data) {
        var le = span.littleEndian
        let spanBytes = withUnsafeBytes(of: &le) { Data($0) }
        let cac = try SwarmSOC.makeCAC(span: spanBytes, payload: payload)
        return (cac.address.web3.hexString.web3.noHexPrefix, spanBytes + payload)
    }

    private final class Node {
        var chunks: [String: Data] = [:]
        var blobs: [String: Data] = [:]
        var bytesCalls: [String] = []
        var chunkError: SwarmRouter.ChunkReadError?
        var bytesError: Error?
    }

    private func router(_ node: Node, budget: SwarmReadBudget? = nil, connected: Bool = false) -> SwarmRouter {
        SwarmRouter(
            isConnected: { _ in connected },
            listFeedsForOrigin: { _ in [] },
            nodeFailureReason: { nil },
            feedOwner: { _, _ in nil },
            readFeed: { _, _, _ in throw SwarmRouter.FeedReadError.notFound },
            readChunkRaw: { address in
                if let error = node.chunkError { throw error }
                guard let raw = node.chunks[address] else { throw SwarmRouter.ChunkReadError.notFound }
                return raw
            },
            readBytes: { reference in
                node.bytesCalls.append(reference)
                if let error = node.bytesError { throw error }
                guard let blob = node.blobs[reference] else { throw SwarmRouter.ChunkReadError.notFound }
                return blob
            },
            readBudget: budget ?? SwarmReadBudget()
        )
    }

    private func read(_ router: SwarmRouter, _ params: [String: Any]) async throws -> [String: Any] {
        try await router.handle(method: "swarm_readData", params: params, origin: origin) as! [String: Any]
    }

    private func expectInvalid(
        _ router: SwarmRouter, _ params: [String: Any], reason: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async -> SwarmRouter.ErrorDetails? {
        do {
            _ = try await read(router, params)
            XCTFail("expected \(reason)", file: file, line: line)
        } catch SwarmRouter.RouterError.invalidParams(let thrown, _, let details) {
            XCTAssertEqual(thrown, reason, file: file, line: line)
            return details
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
        return nil
    }

    // MARK: - Small blobs

    func testABlobInItsRootIsTheRootsPayload() async throws {
        let node = Node()
        let blob = Data("hello swarm".utf8)
        let root = try chunk(span: UInt64(blob.count), payload: blob)
        node.chunks[root.reference] = root.raw
        let result = try await read(router(node), ["reference": root.reference])
        XCTAssertEqual(result["encoding"] as? String, "base64")
        XCTAssertEqual(result["data"] as? String, blob.base64EncodedString())
        XCTAssertEqual(node.bytesCalls, [], "no join for a one-chunk blob")
    }

    func testUppercaseReferencesWork() async throws {
        let node = Node()
        let root = try chunk(span: 3, payload: Data([1, 2, 3]))
        node.chunks[root.reference] = root.raw
        let result = try await read(router(node), ["reference": root.reference.uppercased()])
        XCTAssertEqual(result["data"] as? String, Data([1, 2, 3]).base64EncodedString())
    }

    // MARK: - Larger blobs

    func testALargerBlobIsJoinedByTheNode() async throws {
        let node = Node()
        let root = try chunk(span: 5000, payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        node.blobs[root.reference] = Data(repeating: 0x5a, count: 5000)
        let result = try await read(router(node), ["reference": root.reference])
        XCTAssertEqual(result["data"] as? String, Data(repeating: 0x5a, count: 5000).base64EncodedString())
        XCTAssertEqual(node.bytesCalls, [root.reference])
    }

    /// The span's top byte is an erasure-coding level, not size.
    func testARedundancyEncodedRootIsSizedWithoutItsLevel() async throws {
        let node = Node()
        let root = try chunk(span: 0x8100_0000_0000_24CA, payload: Data(repeating: 0xab, count: 128))
        node.chunks[root.reference] = root.raw
        node.blobs[root.reference] = Data(repeating: 0x01, count: 9418)
        let result = try await read(router(node), ["reference": root.reference])
        XCTAssertEqual((result["data"] as? String).flatMap { Data(base64Encoded: $0) }?.count, 9418)
    }

    func testAJoinOfTheWrongSizeIsAnError() async throws {
        let node = Node()
        let root = try chunk(span: 5000, payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        node.blobs[root.reference] = Data(repeating: 0x5a, count: 4999)
        do {
            _ = try await read(router(node), ["reference": root.reference])
            XCTFail("expected an error")
        } catch SwarmRouter.RouterError.internalError {
            // expected
        }
    }

    func testAMissingChunkUnderTheRootIsChunkNotFound() async throws {
        let node = Node()
        let root = try chunk(span: 5000, payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        _ = await expectInvalid(router(node), ["reference": root.reference], reason: "chunk_not_found")
    }

    func testAJoinThatTimesOutIsNotNotFound() async throws {
        let node = Node()
        let root = try chunk(span: 5000, payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        node.bytesError = BeeAPIClient.Error.timedOut
        do {
            _ = try await read(router(node), ["reference": root.reference])
            XCTFail("expected an error")
        } catch SwarmRouter.RouterError.internalError {
            // -32603, as the spec asks for a timeout
        }
    }

    // MARK: - Root checks

    func testAMissingRootIsChunkNotFound() async throws {
        _ = await expectInvalid(router(Node()), ["reference": String(repeating: "ab", count: 32)], reason: "chunk_not_found")
    }

    func testARootThatIsNotTheRequestedCACIsATypeMismatch() async throws {
        let node = Node()
        let other = try chunk(span: 3, payload: Data([9, 9, 9]))
        let reference = String(repeating: "cd", count: 32)
        node.chunks[reference] = other.raw
        _ = await expectInvalid(router(node), ["reference": reference], reason: "chunk_type_mismatch")
    }

    func testAnUnreachableNodeIsNodeStopped() async throws {
        let node = Node()
        node.chunkError = .unreachable
        do {
            _ = try await read(router(node), ["reference": String(repeating: "ab", count: 32)])
            XCTFail("expected 4900")
        } catch SwarmRouter.RouterError.nodeUnavailable(let reason) {
            XCTAssertEqual(reason, "node-stopped")
        }
    }

    // MARK: - Budget before download

    func testABlobLargerThanTheWholeBudgetIsDataTooLarge() async throws {
        let node = Node()
        let anonymousMax = SwarmReadBudget.Limits.anonymous.maxBytes
        let root = try chunk(span: UInt64(anonymousMax + 1), payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        let details = await expectInvalid(router(node), ["reference": root.reference], reason: "data_too_large")
        XCTAssertEqual(details, .limit(anonymousMax, actual: anonymousMax + 1))
        XCTAssertEqual(node.bytesCalls, [], "refused before the join")
    }

    func testAConnectedOriginGetsTheLargerBudget() async throws {
        let node = Node()
        let size = SwarmReadBudget.Limits.anonymous.maxBytes + 1
        let root = try chunk(span: UInt64(size), payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        node.blobs[root.reference] = Data(repeating: 0, count: size)
        let result = try await read(router(node, connected: true), ["reference": root.reference])
        XCTAssertNotNil(result["data"])
    }

    func testABlobThatDoesntFitWhatIsLeftIsRateLimited() async throws {
        let node = Node()
        let budget = SwarmReadBudget()
        let anonymousMax = SwarmReadBudget.Limits.anonymous.maxBytes
        budget.charge(origin: origin.key, isConnected: false, bytes: anonymousMax - 1000)
        let root = try chunk(span: 5000, payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        let details = await expectInvalid(router(node, budget: budget), ["reference": root.reference], reason: "rate_limited")
        XCTAssertNotNil(details?.values["retryAfterMs"])
        XCTAssertEqual(node.bytesCalls, [], "refused before the join")
    }

    func testTheRootCountsEvenWhenTheReadIsRefused() async throws {
        let node = Node()
        let budget = SwarmReadBudget()
        let anonymousMax = SwarmReadBudget.Limits.anonymous.maxBytes
        let root = try chunk(span: UInt64(anonymousMax + 1), payload: Data(repeating: 0xab, count: 64))
        node.chunks[root.reference] = root.raw
        _ = await expectInvalid(router(node, budget: budget), ["reference": root.reference], reason: "data_too_large")
        // 72 bytes charged: a reservation of everything else now fails.
        XCTAssertFalse(budget.reserve(origin: origin.key, isConnected: false, bytes: anonymousMax - 71))
        XCTAssertTrue(budget.reserve(origin: origin.key, isConnected: false, bytes: anonymousMax - 72))
    }

    // MARK: - Params

    func testReferencesMustBe32BytesOfHex() async throws {
        for bad in [String(repeating: "a", count: 63), String(repeating: "a", count: 128), "zz" + String(repeating: "a", count: 62)] {
            _ = await expectInvalid(router(Node()), ["reference": bad], reason: "invalid_reference")
        }
    }

    func testUnknownOptionsAreRefused() async throws {
        let details = await expectInvalid(
            router(Node()), ["reference": String(repeating: "ab", count: 32), "options": ["decrypt": true]],
            reason: "unsupported_option"
        )
        XCTAssertEqual(details, .option("decrypt"))
    }
}
