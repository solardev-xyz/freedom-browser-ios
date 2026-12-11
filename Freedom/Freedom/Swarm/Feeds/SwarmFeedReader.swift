import Foundation
import web3

/// Reads sequence-feed entries the way SWIP §"Implementation Note:
/// Exact-Match Feed Reads" asks:
///
/// - **An entry at an index** is read by its SOC address
///   (`GET /chunks/{socAddress}`), which is exact. The node's feed lookup
///   is not: it answers with the newest entry it reaches.
/// - **The latest entry** takes only the index from the lookup
///   (`GET /feeds/{owner}/{topic}`, its `swarm-feed-index{,-next}` headers)
///   and then reads the entry at that index. The lookup's body is not the
///   entry: for one that holds a reference (`swarm_updateFeed`'s
///   `timestamp ‖ reference`) the node serves the content it points to, and
///   Ant answers 404 for a 40- or 72-byte entry whose legacy reading doesn't
///   resolve (`ant-retrieval/src/feed.rs`).
/// - **When the lookup answers "not found"**, the update chunks are probed
///   by address, stepping as the node's lookup does, so a live feed whose
///   latest entry Ant can't resolve is neither read as empty nor restarted
///   at index 0 by the next append. (Desktop: `feed-service.js`
///   `findLatestFeedIndex` / `probeFeedHead`.)
@MainActor
struct SwarmFeedReader {
    typealias LookupLatest = @MainActor (_ owner: String, _ topic: String) async throws -> FeedHead
    typealias GetChunk = @MainActor (_ address: String) async throws -> Data
    typealias GetBytes = @MainActor (_ reference: String) async throws -> Data

    struct FeedHead: Equatable {
        let index: UInt64
        let next: UInt64?
    }

    struct Entry: Equatable {
        let payload: Data
        let index: UInt64
        /// Latest reads: the next index as the node (or the probe) reports
        /// it. Explicit reads: `index + 1`.
        let nextIndex: UInt64?
    }

    enum ReadError: Swift.Error, Equatable {
        /// No entry at the index, or no entry at all for a latest read.
        case notFound
        /// The node answered with something that isn't the entry.
        case malformed(String)
        /// The probe went past `maxProbedIndex` without finding the end.
        case probeExhausted
    }

    let lookupLatest: LookupLatest
    let getChunk: GetChunk
    let getBytes: GetBytes

    static func live(bee: BeeAPIClient) -> Self {
        Self(
            lookupLatest: { owner, topic in
                let head = try await bee.getFeedHead(owner: owner, topic: topic)
                return FeedHead(index: head.index, next: head.nextIndex)
            },
            getChunk: { try await bee.getChunk(reference: $0) },
            getBytes: { try await bee.downloadBytes(reference: $0) }
        )
    }

    /// The latest entry, or `ReadError.notFound` for a feed with none.
    func readLatest(owner: String, topic: String) async throws -> Entry {
        guard let head = try await latestHead(owner: owner, topic: topic) else {
            throw ReadError.notFound
        }
        let payload = try await readPayload(owner: owner, topic: topic, index: head.index)
        return Entry(payload: payload, index: head.index, nextIndex: head.next)
    }

    /// The entry at exactly `index`.
    func read(owner: String, topic: String, index: UInt64) async throws -> Entry {
        let payload = try await readPayload(owner: owner, topic: topic, index: index)
        return Entry(payload: payload, index: index, nextIndex: index == .max ? nil : index + 1)
    }

    /// The index the next append writes at: 0 for a feed with no entry.
    func nextWriteIndex(owner: String, topic: String) async throws -> UInt64 {
        guard let head = try await latestHead(owner: owner, topic: topic) else { return 0 }
        return head.next ?? head.index + 1
    }

    /// The latest index and the one after it, or nil for a feed with no
    /// entry. A lookup "not found" (404, or a 500 some nodes answer for a
    /// missing feed — SWIP §"Node error mapping") is checked against the
    /// update chunks before the feed counts as empty.
    func latestHead(owner: String, topic: String) async throws -> FeedHead? {
        do {
            return try await lookupLatest(owner, topic)
        } catch let error as BeeAPIClient.Error where Self.lookupMeansNotFound(error) {
            let head = try await Self.probeHead { index in
                try await updateChunkExists(owner: owner, topic: topic, index: index)
            }
            return head.map { FeedHead(index: $0, next: $0 + 1) }
        }
    }

    static func lookupMeansNotFound(_ error: BeeAPIClient.Error) -> Bool {
        switch error {
        case .notFound, .transient(500): true
        default: false
        }
    }

    // MARK: - Exact reads

    private func readPayload(owner: String, topic: String, index: UInt64) async throws -> Data {
        let address = try Self.socAddress(owner: owner, topic: topic, index: index)
        let chunk: Data
        do {
            chunk = try await getChunk(address)
        } catch BeeAPIClient.Error.notFound {
            throw ReadError.notFound
        }
        switch try Self.decodeEntry(chunk) {
        case .inline(let payload):
            return payload
        case .wrapped(let rootReference, let size):
            let bytes: Data
            do {
                bytes = try await getBytes(rootReference)
            } catch BeeAPIClient.Error.notFound {
                // The update is there but the content it wraps is not.
                throw ReadError.notFound
            }
            guard UInt64(bytes.count) == size else {
                throw ReadError.malformed("node returned \(bytes.count) bytes for a \(size)-byte feed entry")
            }
            return bytes
        }
    }

    private func updateChunkExists(owner: String, topic: String, index: UInt64) async throws -> Bool {
        let address = try Self.socAddress(owner: owner, topic: topic, index: index)
        do {
            _ = try await getChunk(address)
            return true
        } catch BeeAPIClient.Error.notFound {
            // Only a 404 says the update is missing; a 500 or a network
            // error can't tell missing from unreachable, so it propagates.
            return false
        }
    }

    // MARK: - Pure helpers (unit-tested)

    enum DecodedEntry: Equatable {
        /// The entry's bytes, held to the span.
        case inline(Data)
        /// A payload larger than one chunk: the root of the tree
        /// `swarm_writeFeedEntry` uploaded, and the payload's size.
        case wrapped(rootReference: String, size: UInt64)
    }

    /// `identifier(32) ‖ signature(65) ‖ span(8, LE) ‖ payload` → the entry.
    static func decodeEntry(_ chunk: Data) throws -> DecodedEntry {
        let chunk = Data(chunk)  // 0-based indices
        guard chunk.count >= SwarmSOC.socEnvelopeSize else {
            throw ReadError.malformed("update chunk is \(chunk.count) bytes, shorter than a SOC envelope")
        }
        let spanBytes = chunk.subdata(in: (SwarmSOC.socEnvelopeSize - 8)..<SwarmSOC.socEnvelopeSize)
        let body = chunk.subdata(in: SwarmSOC.socEnvelopeSize..<chunk.count)
        let rawSpan = spanBytes.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        // A redundancy-encoded root (top span byte above 128) is never
        // inline: its raw span is huge. Desktop decides on the raw span too.
        let size = SwarmChunkCodec.dataSize(span: spanBytes)
        if rawSpan <= UInt64(SwarmSOC.maxChunkPayloadSize) {
            guard UInt64(body.count) >= size else {
                throw ReadError.malformed("update chunk holds \(body.count) bytes of a \(size)-byte entry")
            }
            return .inline(body.prefix(Int(size)))
        }
        // The tree's root is the CAC over the span as stored (redundancy
        // byte included): that is the address the node joins from.
        let cac = try SwarmSOC.makeCAC(span: spanBytes, payload: body)
        return .wrapped(rootReference: cac.address.web3.hexString.web3.noHexPrefix, size: size)
    }

    static func socAddress(owner: String, topic: String, index: UInt64) throws -> String {
        guard let topicBytes = Data(hex: topic), topicBytes.count == 32,
              let ownerBytes = Data(hex: owner), ownerBytes.count == 20 else {
            throw ReadError.malformed("owner or topic is not hex of the right length")
        }
        let identifier = SwarmSOC.feedIdentifier(topic: topicBytes, index: index)
        return SwarmSOC.socAddress(identifier: identifier, ownerAddress: ownerBytes)
            .web3.hexString.web3.noHexPrefix
    }

    /// Highest index the probe looks for: 2^40 updates is far beyond any
    /// real feed and bounds the probe to ~80 chunk reads (desktop's bound).
    static let maxProbedIndex: UInt64 = 1 << 40

    /// The latest index of a feed whose updates start at 0, found by
    /// reading update chunks: from the highest index known to exist, try
    /// 1, 2, 4, … past it until one is missing, then bisect — the steps
    /// Ant's own lookup takes, so a feed with a gap reads as the node
    /// reads it. Nil when index 0 is missing.
    static func probeHead(exists: (UInt64) async throws -> Bool) async throws -> UInt64? {
        guard try await exists(0) else { return nil }
        var low: UInt64 = 0   // known to exist
        var step: UInt64 = 1
        var high: UInt64      // known to be missing
        while true {
            let candidate = low + step
            guard candidate <= maxProbedIndex else { throw ReadError.probeExhausted }
            if try await exists(candidate) {
                low = candidate
                step *= 2
            } else {
                high = candidate
                break
            }
        }
        while high - low > 1 {
            let mid = low + (high - low) / 2
            if try await exists(mid) { low = mid } else { high = mid }
        }
        return low
    }
}
