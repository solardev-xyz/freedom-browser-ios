import Foundation

/// What a range-capped log scan is asking for: an `eth_getLogs` over a
/// numeric block range, with the caller's error classifiers (desktop
/// `logRange`). Only the Swarm node's scans through `AntChainBridge` are
/// range-capped; every other read leaves `Options.rangeCapOf` unset.
nonisolated struct LogScanRange: @unchecked Sendable {
    let fromBlock: Int
    let toBlock: Int
    let capOf: @Sendable (Swift.Error) -> Int?
    let rank: @Sendable (Swift.Error) -> ChainDataRouter.ErrorRank

    /// Both ends inclusive.
    var span: Int { toBlock - fromBlock + 1 }

    /// An endpoint's own range cap doesn't end the walk: another endpoint
    /// may serve the span (desktop `endpointCap`).
    func rankOfEndpoint(_ error: Swift.Error) -> ChainDataRouter.ErrorRank {
        let rank = rank(error)
        if case .request = rank, capOf(error) != nil { return .hint }
        return rank
    }

    /// Nil when the request is not an `eth_getLogs` over two numeric
    /// block numbers (a tag such as `latest`, or a missing end, is never
    /// filtered or learned from). Desktop `logQuerySpan`.
    init?(
        method: String, params: [Any],
        capOf: @escaping @Sendable (Swift.Error) -> Int?,
        rank: @escaping @Sendable (Swift.Error) -> ChainDataRouter.ErrorRank
    ) {
        guard method == "eth_getLogs", let filter = params.first as? [String: Any],
              let from = Self.blockNumber(filter["fromBlock"]),
              let to = Self.blockNumber(filter["toBlock"]), to >= from else { return nil }
        fromBlock = from
        toBlock = to
        self.capOf = capOf
        self.rank = rank
    }

    static func blockNumber(_ value: Any?) -> Int? {
        guard let s = value as? String, s.count > 2, s.count <= 15, s.lowercased().hasPrefix("0x") else { return nil }
        return Int(s.dropFirst(2), radix: 16)
    }

    static func hex(_ block: Int) -> String { "0x" + String(block, radix: 16) }
}

/// What each RPC endpoint can serve for a range-capped log scan,
/// learned from its refusals (desktop `logRangeState`). Process-local
/// like `AdaptiveRouting`: nothing is saved, and a cap is relearned with
/// one refusal.
@MainActor
final class LogRangeMemory {
    struct Entry {
        /// The smallest span the endpoint refused; nil while none was.
        var refusedFrom: Int?
        var capUntil: Date = .distantPast
        /// An endpoint that failed for its own reasons sits out until then.
        var coolUntil: Date = .distantPast
        /// The spans the endpoint refused for their width: by a range limit,
        /// or as a bad request. A timeout or a throttle is neither. Each says
        /// it of the wider ones too.
        var refused: [Recent] = []
        /// The spans it answered. Each says it of the narrower ones too.
        var answered: [Recent] = []
    }

    /// A span, and until when what an endpoint said to it counts.
    struct Recent {
        let span: Int
        let until: Date
    }

    /// How long a learned cap holds. After that the endpoint is asked for
    /// wider spans again, so a provider that raises its limit is noticed.
    static let capTTL: TimeInterval = 30 * 60
    /// How long a scan leaves out an endpoint that hung, refused the
    /// connection, throttled or failed some other way that does not
    /// depend on the requested range.
    static let cooldown: TimeInterval = 30
    /// Quorum rounds per scan: the first, and one with the endpoints left
    /// after the first round's failures were taken out.
    static let quorumRounds = 2

    private var entries: [String: Entry] = [:]
    private var disputedUntil: [Int: Date] = [:]
    private let clock: () -> Date

    init(clock: @escaping () -> Date = Date.init) {
        self.clock = clock
    }

    private static func key(_ chainID: Int, _ url: URL) -> String { "\(chainID) \(url.absoluteString)" }

    /// The widest span `url` is expected to serve now: 0 while it cools
    /// down, `Int.max` while no cap is known.
    func servableSpan(chainID: Int, url: URL) -> Int {
        guard let entry = entries[Self.key(chainID, url)] else { return .max }
        let now = clock()
        if entry.coolUntil > now { return 0 }
        guard let refused = entry.refusedFrom, entry.capUntil > now else { return .max }
        return refused - 1
    }

    /// The widest span `m` of `urls` can serve together: what a quorum
    /// can still verify. 0 when fewer than `m` can serve any span.
    func quorumSpan(chainID: Int, urls: [URL], m: Int) -> Int {
        let spans = urls.map { servableSpan(chainID: chainID, url: $0) }.sorted(by: >)
        return spans.count >= m && m > 0 ? spans[m - 1] : 0
    }

    /// The widest span any one of `urls` can serve now. 0 when every one
    /// cools down.
    func widestSpan(chainID: Int, urls: [URL]) -> Int {
        urls.map { servableSpan(chainID: chainID, url: $0) }.max() ?? 0
    }

    /// Whether `url` has said that it doesn't serve so wide a span.
    func refuses(chainID: Int, url: URL, span: Int) -> Bool {
        let now = clock()
        return entries[Self.key(chainID, url)]?.refused.contains { $0.span <= span && $0.until > now } ?? false
    }

    /// Whether `url` has answered a scan of so wide a span in the last
    /// `capTTL`, whatever it says to one now.
    func hasServed(chainID: Int, url: URL, span: Int) -> Bool {
        let now = clock()
        return entries[Self.key(chainID, url)]?.answered.contains { $0.span >= span && $0.until > now } ?? false
    }

    /// Two endpoints have answered a scan differently. One of them is wrong,
    /// and nothing says which: for a while no scan of the chain rests on one
    /// answer, also once the other endpoint refuses the span.
    func noteDispute(chainID: Int) {
        disputedUntil[chainID] = clock().addingTimeInterval(Self.capTTL)
    }

    func isDisputed(chainID: Int) -> Bool {
        disputedUntil[chainID].map { $0 > clock() } ?? false
    }

    /// An answer ends a cooldown, and an answer at or above an expired
    /// cap clears it: the provider raised its limit.
    func noteAnswer(chainID: Int, url: URL, span: Int) {
        let key = Self.key(chainID, url)
        var entry = entries[key] ?? Entry()
        entry.coolUntil = .distantPast
        if let refused = entry.refusedFrom, span >= refused { entry.refusedFrom = nil }
        let now = clock()
        entry.refused.removeAll { $0.span <= span }
        entry.answered.removeAll { $0.span <= span || $0.until <= now }
        entry.answered.append(Recent(span: span, until: now.addingTimeInterval(Self.capTTL)))
        entries[key] = entry
    }

    /// Learn from one endpoint's failed log query. A cap the reply names,
    /// or a range limit or upstream query timeout without one, bounds the
    /// span it is asked for. A failure that does not depend on the range
    /// (a hang, refused connection, throttle, lagging node) cools it down
    /// instead. Anything else (a reply that may be a throttle or a
    /// result-count cap) is not learned from. Desktop `noteLogRangeFailure`.
    func noteFailure(chainID: Int, url: URL, range: LogScanRange, error: Swift.Error) {
        let key = Self.key(chainID, url)
        var entry = entries[key] ?? Entry()
        let now = clock()
        let rank = range.rank(error)
        let clientTimeout = ChainDataRouter.failureKind(error) == .timeout
        var refusedFrom: Int?, tooWideFrom: Int?
        if let cap = range.capOf(error), cap > 0, cap < .max {
            (refusedFrom, tooWideFrom) = (cap + 1, cap + 1)
        } else if case RPCError.httpStatus(400) = error {
            // dRPC's free plan above 100 blocks.
            tooWideFrom = range.span
        }
        if let tooWideFrom {
            entry.refused.removeAll { $0.span >= tooWideFrom || $0.until <= now }
            entry.refused.append(Recent(span: tooWideFrom, until: now.addingTimeInterval(Self.capTTL)))
        }
        if refusedFrom == nil, !clientTimeout, rank >= .timeout {
            refusedFrom = range.span
        }
        if let refusedFrom {
            if let current = entry.refusedFrom, entry.capUntil > now {
                entry.refusedFrom = min(current, refusedFrom)
            } else {
                entry.refusedFrom = refusedFrom
            }
            entry.capUntil = now.addingTimeInterval(Self.capTTL)
        } else if clientTimeout || rank <= .endpoint {
            entry.coolUntil = now.addingTimeInterval(Self.cooldown)
        } else if tooWideFrom == nil {
            return
        }
        entries[key] = entry
    }

    func entry(chainID: Int, url: URL) -> Entry? { entries[Self.key(chainID, url)] }
}

/// What a range-capped scan gets when nothing in the read order can serve
/// its span: a range limit naming the widest span that can be served (by a
/// quorum, or by one endpoint where the direct tier may answer), so Ant
/// narrows its window to it. It ends the walk.
enum LogRangeRefusal {
    static let code = -32005

    static func error(span: Int) -> WalletRPC.Error {
        .rpc(code: code, message: "query exceeds max block range \(span)", data: nil)
    }
}
