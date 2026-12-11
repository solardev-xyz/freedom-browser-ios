import XCTest
@testable import Freedom

/// `SwarmFeedReader`: SWIP §"Implementation Note: Exact-Match Feed Reads"
/// against a fake node that holds update chunks by SOC address.
@MainActor
final class SwarmFeedReaderTests: XCTestCase {
    private let owner = "1111111111111111111111111111111111111111"
    private let topic = String(repeating: "ab", count: 32)

    // MARK: - Fake node

    /// Update chunks by feed index, a scripted lookup, and `/bytes` blobs.
    private final class FakeNode {
        var entries: [UInt64: Data] = [:]          // index → SOC chunk bytes
        var lookup: () throws -> SwarmFeedReader.FeedHead = { throw BeeAPIClient.Error.notFound }
        var chunkError: [UInt64: BeeAPIClient.Error] = [:]
        var blobs: [String: Data] = [:]
        var bytesError: BeeAPIClient.Error?
        var chunkReads: [UInt64] = []
    }

    private func reader(_ node: FakeNode) throws -> SwarmFeedReader {
        // Address → index, for the indexes a test can touch.
        var byAddress: [String: UInt64] = [:]
        for index in Array(UInt64(0)...64) + [UInt64(1) << 40] {
            byAddress[try SwarmFeedReader.socAddress(owner: owner, topic: topic, index: index)] = index
        }
        return SwarmFeedReader(
            lookupLatest: { _, _ in try node.lookup() },
            getChunk: { address in
                guard let index = byAddress[address] else { throw BeeAPIClient.Error.notFound }
                node.chunkReads.append(index)
                if let error = node.chunkError[index] { throw error }
                guard let chunk = node.entries[index] else { throw BeeAPIClient.Error.notFound }
                return chunk
            },
            getBytes: { reference in
                if let error = node.bytesError { throw error }
                guard let blob = node.blobs[reference] else { throw BeeAPIClient.Error.notFound }
                return blob
            }
        )
    }

    /// `identifier(32) ‖ signature(65) ‖ span(8, LE) ‖ body`. The reader
    /// doesn't verify the signature (the node validated the chunk).
    private func socChunk(span: UInt64, body: Data) -> Data {
        var le = span.littleEndian
        return Data(repeating: 0x11, count: 32) + Data(repeating: 0x22, count: 65)
            + withUnsafeBytes(of: &le) { Data($0) } + body
    }

    private func inlineEntry(_ text: String) -> Data {
        socChunk(span: UInt64(text.utf8.count), body: Data(text.utf8))
    }

    // MARK: - Entry decoding

    func testInlineEntryIsHeldToItsSpan() throws {
        let chunk = socChunk(span: 2, body: Data([0x68, 0x69, 0x00, 0x00]))
        XCTAssertEqual(try SwarmFeedReader.decodeEntry(chunk), .inline(Data([0x68, 0x69])))
    }

    func testAnEntryShorterThanItsSpanIsMalformed() {
        let chunk = socChunk(span: 10, body: Data([0x01, 0x02]))
        XCTAssertThrowsError(try SwarmFeedReader.decodeEntry(chunk))
    }

    func testAChunkShorterThanTheEnvelopeIsMalformed() {
        XCTAssertThrowsError(try SwarmFeedReader.decodeEntry(Data(repeating: 0, count: 50)))
    }

    func testAWrappedEntryNamesTheRootOfItsTree() throws {
        let body = Data(repeating: 0x33, count: 64)  // two child references
        var le = UInt64(5000).littleEndian
        let span = withUnsafeBytes(of: &le) { Data($0) }
        let root = try SwarmSOC.makeCAC(span: span, payload: body).address.web3.hexString.web3.noHexPrefix
        XCTAssertEqual(
            try SwarmFeedReader.decodeEntry(socChunk(span: 5000, body: body)),
            .wrapped(rootReference: root, size: 5000)
        )
    }

    /// Seen on mainnet (the adblock update feed): an entry whose wrapped
    /// root carries redundancy level 1 in the span's top byte
    /// (`0x81000000000024ca`). Its size is 9,418 bytes, not 9.3·10^18.
    func testARedundancyEncodedRootIsWrappedWithItsRealSize() throws {
        let body = Data(repeating: 0x33, count: 128)
        let span = UInt64(0x8100_0000_0000_24CA)
        var le = span.littleEndian
        let spanBytes = withUnsafeBytes(of: &le) { Data($0) }
        let root = try SwarmSOC.makeCAC(span: spanBytes, payload: body).address.web3.hexString.web3.noHexPrefix
        XCTAssertEqual(
            try SwarmFeedReader.decodeEntry(socChunk(span: span, body: body)),
            .wrapped(rootReference: root, size: 9418)
        )
    }

    func testDataSizeClearsOnlyARedundancyByte() {
        func size(_ span: UInt64) -> UInt64 {
            var le = span.littleEndian
            return SwarmChunkCodec.dataSize(span: withUnsafeBytes(of: &le) { Data($0) })
        }
        XCTAssertEqual(size(0x8100_0000_0000_24CA), 9418)
        XCTAssertEqual(size(0x8400_0000_0010_0000), 0x10_0000)
        XCTAssertEqual(size(0x8000_0000_0000_0005), 0x8000_0000_0000_0005, "128 is not a level marker")
        XCTAssertEqual(size(4096), 4096)
    }

    // MARK: - Probe

    private func probe(existing: Set<UInt64>) async throws -> UInt64? {
        try await SwarmFeedReader.probeHead { existing.contains($0) }
    }

    func testProbeOnAnEmptyFeedFindsNothing() async throws {
        let head = try await probe(existing: [])
        XCTAssertNil(head)
    }

    func testProbeFindsTheHeadOfAContiguousFeed() async throws {
        for last in [UInt64(0), 1, 5, 9, 16, 33] {
            let head = try await probe(existing: Set(0...last))
            XCTAssertEqual(head, last, "feed 0...\(last)")
        }
    }

    /// Stepping 1, 2, 4, … stops at a gap as the node's lookup would.
    func testProbeStopsAtAGapLikeTheNode() async throws {
        let head = try await probe(existing: [0, 1, 2, 4, 5, 6])
        XCTAssertEqual(head, 2)
    }

    func testProbePropagatesNodeErrors() async {
        do {
            _ = try await SwarmFeedReader.probeHead { index in
                if index == 1 { throw BeeAPIClient.Error.transient(500) }
                return true
            }
            XCTFail("expected the 500 to propagate")
        } catch {
            XCTAssertEqual(error as? BeeAPIClient.Error, .transient(500))
        }
    }

    // MARK: - Latest reads

    /// The lookup's body is never the entry: the reader takes the index
    /// from it and reads the entry by address. An updateFeed entry
    /// (timestamp ‖ reference) comes back as its 40 bytes.
    func testLatestReadReturnsTheStoredEntryAtTheLookupIndex() async throws {
        let node = FakeNode()
        let referenceEntry = Data(repeating: 0x07, count: 8) + Data(repeating: 0xcd, count: 32)
        node.entries[4] = socChunk(span: 40, body: referenceEntry)
        node.lookup = { .init(index: 4, next: 5) }
        let entry = try await reader(node).readLatest(owner: owner, topic: topic)
        XCTAssertEqual(entry, .init(payload: referenceEntry, index: 4, nextIndex: 5))
        XCTAssertEqual(node.chunkReads, [4])
    }

    /// Ant answers 404 for a live feed whose latest 40/72-byte entry has no
    /// resolvable legacy reading: the probe finds the head instead of
    /// reporting the feed empty.
    func testLatestReadProbesWhenTheLookupSaysNotFound() async throws {
        let node = FakeNode()
        for i in 0...3 { node.entries[UInt64(i)] = inlineEntry("entry \(i)") }
        node.lookup = { throw BeeAPIClient.Error.notFound }
        let entry = try await reader(node).readLatest(owner: owner, topic: topic)
        XCTAssertEqual(entry, .init(payload: Data("entry 3".utf8), index: 3, nextIndex: 4))
    }

    func testALookupFiveHundredIsCheckedTheSameWay() async throws {
        let node = FakeNode()
        node.entries[0] = inlineEntry("only")
        node.lookup = { throw BeeAPIClient.Error.transient(500) }
        let entry = try await reader(node).readLatest(owner: owner, topic: topic)
        XCTAssertEqual(entry.index, 0)
    }

    func testAFeedWithNoEntryIsNotFound() async throws {
        let node = FakeNode()
        do {
            _ = try await reader(node).readLatest(owner: owner, topic: topic)
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? SwarmFeedReader.ReadError, .notFound)
        }
    }

    func testAnUnreachableNodeIsNeverReadAsEmpty() async throws {
        let node = FakeNode()
        node.lookup = { throw BeeAPIClient.Error.notRunning }
        do {
            _ = try await reader(node).readLatest(owner: owner, topic: topic)
            XCTFail("expected notRunning")
        } catch {
            XCTAssertEqual(error as? BeeAPIClient.Error, .notRunning)
            XCTAssertEqual(node.chunkReads, [], "no probe on a node that doesn't answer")
        }
    }

    // MARK: - Explicit reads

    func testExplicitReadIsExactAndGivesIndexPlusOne() async throws {
        let node = FakeNode()
        node.entries[0] = inlineEntry("zero")
        node.entries[5] = inlineEntry("five")
        let entry = try await reader(node).read(owner: owner, topic: topic, index: 5)
        XCTAssertEqual(entry, .init(payload: Data("five".utf8), index: 5, nextIndex: 6))
    }

    func testAMissingIndexIsNotFound() async throws {
        let node = FakeNode()
        node.entries[5] = inlineEntry("five")
        do {
            _ = try await reader(node).read(owner: owner, topic: topic, index: 3)
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? SwarmFeedReader.ReadError, .notFound)
        }
    }

    func testAChunkFiveHundredPropagates() async throws {
        let node = FakeNode()
        node.chunkError[2] = .transient(500)
        do {
            _ = try await reader(node).read(owner: owner, topic: topic, index: 2)
            XCTFail("expected the 500")
        } catch {
            XCTAssertEqual(error as? BeeAPIClient.Error, .transient(500))
        }
    }

    func testAWrappedEntryIsReturnedWhole() async throws {
        let node = FakeNode()
        let body = Data(repeating: 0x33, count: 64)
        node.entries[1] = socChunk(span: 5000, body: body)
        guard case .wrapped(let root, _) = try SwarmFeedReader.decodeEntry(node.entries[1]!) else {
            return XCTFail("expected a wrapped entry")
        }
        node.blobs[root] = Data(repeating: 0x44, count: 5000)
        let entry = try await reader(node).read(owner: owner, topic: topic, index: 1)
        XCTAssertEqual(entry.payload, Data(repeating: 0x44, count: 5000))
    }

    /// SWIP: a timeout or connection failure MUST NOT read as
    /// `entry_not_found`. The old path reported any `/bytes` failure so.
    func testAWrappedEntryWhoseTreeTheNodeCantServeIsNotNotFound() async throws {
        let node = FakeNode()
        node.entries[1] = socChunk(span: 5000, body: Data(repeating: 0x33, count: 64))
        node.bytesError = .timedOut
        do {
            _ = try await reader(node).read(owner: owner, topic: topic, index: 1)
            XCTFail("expected the timeout")
        } catch {
            XCTAssertEqual(error as? BeeAPIClient.Error, .timedOut)
        }
    }

    func testAWrappedEntryOfTheWrongSizeIsMalformed() async throws {
        let node = FakeNode()
        node.entries[1] = socChunk(span: 5000, body: Data(repeating: 0x33, count: 64))
        guard case .wrapped(let root, _) = try SwarmFeedReader.decodeEntry(node.entries[1]!) else {
            return XCTFail("expected a wrapped entry")
        }
        node.blobs[root] = Data(repeating: 0x44, count: 4999)
        do {
            _ = try await reader(node).read(owner: owner, topic: topic, index: 1)
            XCTFail("expected malformed")
        } catch SwarmFeedReader.ReadError.malformed {
            // expected
        }
    }

    // MARK: - Next write index

    func testAnEmptyFeedStartsAtZero() async throws {
        let index = try await reader(FakeNode()).nextWriteIndex(owner: owner, topic: topic)
        XCTAssertEqual(index, 0)
    }

    func testTheNodesNextIndexDrivesAppends() async throws {
        let node = FakeNode()
        node.lookup = { .init(index: 4, next: 5) }
        let index = try await reader(node).nextWriteIndex(owner: owner, topic: topic)
        XCTAssertEqual(index, 5)
    }

    func testWithoutANextIndexTheAppendGoesAfterTheLatest() async throws {
        let node = FakeNode()
        node.lookup = { .init(index: 9, next: nil) }
        let index = try await reader(node).nextWriteIndex(owner: owner, topic: topic)
        XCTAssertEqual(index, 10)
    }

    /// The bug this fixes: Ant's lookup 404s on a live feed, and the next
    /// append went back to index 0, over the feed's first entry.
    func testALiveFeedTheLookupCantResolveIsContinuedNotRestarted() async throws {
        let node = FakeNode()
        for i in 0...6 { node.entries[UInt64(i)] = inlineEntry("e\(i)") }
        node.lookup = { throw BeeAPIClient.Error.notFound }
        let index = try await reader(node).nextWriteIndex(owner: owner, topic: topic)
        XCTAssertEqual(index, 7)
    }
}
