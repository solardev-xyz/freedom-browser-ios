import XCTest
@testable import Freedom

/// The Swarm node's log scans through the bridge: range-capped quorum
/// rounds (desktop freedom-browser #493), and one endpoint's answer for a
/// wallet scan no quorum can serve (desktop #1148).
@MainActor
final class LogScanRoutingTests: XCTestCase {
    private var bundle: ChainStackBundle!
    private var transport: ScanTransport!
    private var router: ChainDataRouter!
    private var bridge: AntChainBridge!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var seen = 0

    private let gnosis = AntChainBridge.chainID
    private let sender = "0x00000000000000000000000000000000000000aa"
    private let postage = "0x45a1502382541cd610cc9068e88727426b696293"
    private let deployBlock = 16_514_506
    private let head = 48_589_636

    /// Answers per host from the request's block range.
    final class ScanTransport: @unchecked Sendable {
        private let lock = NSLock()
        var respond: (_ host: String, _ from: Int, _ to: Int) -> Result<Data, Error> = { _, _, _ in
            .failure(URLError(.cannotConnectToHost))
        }
        private(set) var hits: [(host: String, from: Int, to: Int)] = []
        /// How long a host takes.
        var delays: [String: Duration] = [:]

        var closure: ChainDataRouter.Transport {
            { [self] url, body, _ in
                let params = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["params"] as? [Any]
                let filter = params?.first as? [String: Any]
                let from = LogScanRange.blockNumber(filter?["fromBlock"]) ?? -1
                let to = LogScanRange.blockNumber(filter?["toBlock"]) ?? -1
                let host = url.host ?? ""
                let (respond, delay) = lock.withLock {
                    hits.append((host, from, to))
                    return (self.respond, delays[host])
                }
                if let delay { try await Task.sleep(for: delay) }
                return try respond(host, from, to).get()
            }
        }

        func hits(_ host: String) -> Int { lock.withLock { hits.filter { $0.host == host }.count } }
    }

    override func setUp() async throws {
        try await super.setUp()
        bundle = try ChainStackBundle(clock: { [unowned self] in now }, orderer: { $0 })
        bundle.chainStore.updateRPCURLs(forChainID: gnosis, ["https://full.example", "https://capped.example", "https://free.example"])
        bundle.registry.policyOverrides[gnosis] = ChainAccessPolicy.default(forChainID: gnosis)
        transport = ScanTransport()
        router = ChainDataRouter(registry: bundle.registry, transport: transport.closure, clock: { [unowned self] in now })
        bridge = AntChainBridge(router: router)
    }

    // MARK: - Fixtures

    private func padded(_ address: String) -> String {
        "0x" + String(repeating: "0", count: 24) + address.dropFirst(2)
    }

    private let xbzz = "0xdBF3Ea6F5beE45c02255B2c26a16F300502F68da"
    private let transferTopic = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
    private let batchCreatedTopic = "0x9b088e2c89b322a3c1d81515e1c88db3d386d022926f0e2d0b9b5813b7413d58"

    /// The wallet scan unless told otherwise.
    private func scanRequest(from: Int, to: Int, address: String? = nil, topics: [Any]? = nil) -> String {
        let filter: [String: Any] = [
            "address": address ?? xbzz,
            "topics": topics ?? [transferTopic, padded(sender)],
            "fromBlock": LogScanRange.hex(from),
            "toBlock": LogScanRange.hex(to),
        ]
        let body: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "eth_getLogs", "params": [filter]]
        return String(decoding: try! JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private struct Transfer {
        let block: Int
        let tx: String
        let logIndex: Int
        let to: String
        let value: UInt64
    }

    private let transfers = [
        Transfer(block: 20_000_000, tx: "0x" + String(repeating: "1", count: 64), logIndex: 3, to: "0x45a1502382541cd610cc9068e88727426b696293", value: 1_000_000),
        Transfer(block: 41_000_000, tx: "0x" + String(repeating: "2", count: 64), logIndex: 12, to: "0x9639ae4c7a8fa9efe585738d516a3915ddd02aad", value: 25),
    ]

    private func rpcLog(_ t: Transfer) -> [String: Any] {
        [
            "address": xbzz,
            "topics": [transferTopic, padded(sender), padded(t.to)],
            "data": "0x" + String(repeating: "0", count: 64 - String(t.value, radix: 16).count) + String(t.value, radix: 16),
            "blockNumber": LogScanRange.hex(t.block),
            "transactionHash": t.tx,
            "logIndex": LogScanRange.hex(t.logIndex),
            "removed": false,
        ]
    }

    private func result(_ value: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "result": value])
    }

    private func rpcError(_ code: Int, _ message: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "error": ["code": code, "message": message]])
    }

    /// The app's three Gnosis RPCs as measured on 2026-12-23:
    /// `rpc.gnosischain.com` serves the whole history, publicnode 10,000
    /// blocks (its gateway refuses above 50,000, the node behind it above
    /// 10,000 and with another code), dRPC's free plan 100 (as HTTP 400).
    private func publicEndpoints(logs: [Transfer], down: Set<String> = []) {
        transport.respond = { [unowned self] host, from, to in
            let span = to - from + 1
            if down.contains(host) { return .failure(URLError(.cannotConnectToHost)) }
            switch host {
            case "capped.example" where span > 50_000:
                return .success(rpcError(-32701, "exceed maximum block range: 50000"))
            case "capped.example" where span > 10_000:
                return .success(rpcError(-32602, "Logs request reads \(span) blocks without the log index, over the maximum of 10000 per request. Use a narrower fromBlock/toBlock range or increase Receipt.MaxBlockDepth."))
            case "free.example" where span > 100:
                return .failure(RPCError.httpStatus(400))
            default:
                return .success(result(logs.filter { $0.block >= from && $0.block <= to }.map(rpcLog)))
            }
        }
    }

    /// Hosts asked since the last call, in order.
    private func asked() -> [String] {
        defer { seen = transport.hits.count }
        return transport.hits.dropFirst(seen).map { $0.host.replacingOccurrences(of: ".example", with: "") }.sorted()
    }

    /// The pool goes by the real clock, so it is told to forget who failed.
    private func pass(_ seconds: TimeInterval) {
        now += seconds
        bundle.registry.invalidateAllPools()
    }

    private func serve(_ raw: String) async throws -> [String: Any] {
        let served = await bridge.serve(raw)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(served).utf8)) as? [String: Any])
    }

    /// The tier that answers a scan, or nil when none does.
    private func source(_ raw: String) async -> ChainSource? {
        let request = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let params = request?["params"] as? [Any] ?? []
        return try? await router.request(
            chainID: gnosis, method: "eth_getLogs", params: params,
            options: AntChainBridge.logScanOptions(params: params)
        ).source
    }

    private func refusal(_ response: [String: Any]) -> (code: Int, message: String)? {
        guard let error = response["error"] as? [String: Any], let code = error["code"] as? Int else { return nil }
        return (code, error["message"] as? String ?? "")
    }

    // MARK: - The wallet scan

    func testFirstWalletScanIsOneAnswerFromTheEndpointThatServesIt() async throws {
        publicEndpoints(logs: transfers)
        let response = try await serve(scanRequest(from: deployBlock, to: head))
        let logs = try XCTUnwrap(response["result"] as? [[String: Any]], "\(response)")
        XCTAssertEqual(logs.map { $0["transactionHash"] as? String }, transfers.map(\.tx))
        XCTAssertEqual(asked(), ["capped", "free", "full"], "the quorum round's answer is reused")

        // Caps are known now: no quorum round for a span none can serve.
        let again = try await serve(scanRequest(from: deployBlock, to: head))
        XCTAssertEqual((again["result"] as? [Any])?.count, 2, "\(again)")
        XCTAssertEqual(asked(), ["full"])
        let tier = await source(scanRequest(from: deployBlock, to: head))
        XCTAssertEqual(tier, .direct, "one endpoint's word is never labelled verified")
    }

    /// More than 10,000 blocks (14 hours of Gnosis) offline.
    func testCatchUpWiderThanTheQuorumServes() async throws {
        publicEndpoints(logs: transfers)
        let from = transfers[1].block - 100
        let response = try await serve(scanRequest(from: from, to: from + 39_999))
        XCTAssertEqual((response["result"] as? [Any])?.count, 1, "\(response)")
    }

    func testSpanAQuorumServesIsVerified() async throws {
        publicEndpoints(logs: transfers)
        let from = transfers[1].block - 100
        let response = try await serve(scanRequest(from: from, to: from + 4_999))
        XCTAssertEqual((response["result"] as? [Any])?.count, 1, "\(response)")
        XCTAssertTrue(Set(asked()).isSuperset(of: ["capped", "full"]))
        let tier = await source(scanRequest(from: from, to: from + 4_999))
        XCTAssertEqual(tier, .quorum)
    }

    /// One endpoint leaves a transfer out, the other lists it.
    func testDisagreementIsNeverSettledByOneEndpoint() async throws {
        let from = transfers[1].block - 100
        transport.respond = { [unowned self] host, _, _ in
            switch host {
            case "full.example": .success(result([Any]()))
            case "capped.example": .success(result([rpcLog(transfers[1])]))
            default: .failure(RPCError.httpStatus(400))
            }
        }
        for _ in 0..<2 {
            let response = try await serve(scanRequest(from: from, to: from + 4_999))
            XCTAssertNil(response["result"], "\(response)")
        }
    }

    /// Also where the one that lists the transfer then refuses the span, in
    /// the second round or in the next scan. After a while the refusals count.
    func testADisagreementIsRemembered() async throws {
        let from = transfers[1].block - 100, scan = scanRequest(from: from, to: from + 4_999)
        bundle.chainStore.updateRPCURLs(forChainID: gnosis, ["a", "b", "c", "d"].map { "https://\($0).example" })
        transport.respond = { [unowned self] host, _, _ in
            switch host {
            case "a.example": .success(result([Any]()))
            case "b.example" where transport.hits(host) == 1: .success(result([rpcLog(transfers[1])]))
            case "b.example": .failure(RPCError.httpStatus(400))
            default: .success(rpcError(-32701, "exceed maximum block range: 100"))
            }
        }
        for _ in 0..<2 {
            let response = try await serve(scan)
            XCTAssertNil(response["result"], "\(response)")
        }
        XCTAssertGreaterThan(transport.hits("b.example"), 1)
        pass(LogRangeMemory.capTTL + 1)
        _ = try await serve(scan)
        let later = try await serve(scan)
        XCTAssertNotNil(later["result"], "\(later)")
    }

    /// Six endpoints in two rounds. The first one answers, and then refuses:
    /// what it said is neither its successor's word nor nobody's.
    func testAnAnswerOfOneThatThenRefusesSettlesNothing() async throws {
        let from = transfers[1].block - 100, scan = scanRequest(from: from, to: from + 4_999)
        for isListed in [false, true] {
            for (count, m) in [(6, 2), (4, 2)] {
                let hosts = ["a", "b", "c", "d", "e", "f"].prefix(count).map { "https://\($0).example" }
                bundle.chainStore.updateRPCURLs(forChainID: gnosis, Array(hosts))
                bundle.registry.policyOverrides[gnosis] = ChainAccessPolicy(
                    readOrder: [.quorum, .direct], broadcastOrder: [.direct], quorumK: 3, quorumM: m
                )
                now += 3_600
                pass(1)
                router = ChainDataRouter(registry: bundle.registry, transport: transport.closure, clock: { [unowned self] in now })
                bridge = AntChainBridge(router: router)
                let last = count == 6 ? "f.example" : "d.example"
                var first = true
                transport.respond = { [unowned self] host, _, _ in
                    switch host {
                    case "a.example" where first:
                        first = false
                        return .success(result(isListed ? [rpcLog(transfers[1])] : []))
                    case "a.example": return .failure(RPCError.httpStatus(400))
                    case last: return .success(result(isListed ? [] : [rpcLog(transfers[1])]))
                    default: return .success(rpcError(-32701, "exceed maximum block range: 100"))
                    }
                }
                for _ in 0..<2 {
                    let response = try await serve(scan)
                    XCTAssertNil(response["result"], "\(count): \(response)")
                }
                XCTAssertFalse(first)
            }
        }
    }

    /// Two that agree on a span, and a second later one of them doesn't serve
    /// it any more: the other one can't take back what both have said.
    func testOneCannotTakeBackWhatTwoHaveSaid() async throws {
        let from = transfers[1].block - 100, scan = scanRequest(from: from, to: from + 4_999)
        var logs: [Any] = [rpcLog(transfers[1])], hasCap = false
        transport.respond = { [unowned self] host, _, _ in
            switch host {
            case "full.example": .success(result(logs))
            case "capped.example" where !hasCap: .success(result([rpcLog(transfers[1])]))
            case "capped.example": .success(rpcError(-32701, "exceed maximum block range: 100"))
            default: .failure(RPCError.httpStatus(400))
            }
        }
        let both = try await serve(scan)
        XCTAssertEqual((both["result"] as? [Any])?.count, 1, "\(both)")
        (logs, hasCap) = ([], true)
        now += 1
        for _ in 0..<2 {
            let response = try await serve(scan)
            XCTAssertNil(response["result"], "\(response)")
        }
    }

    /// The lone endpoint takes its time over a span that nobody else serves.
    /// Meanwhile another scan finds that it leaves a transfer out, or the
    /// others' refusals are too old to count.
    func testWhatTheOthersSayMeanwhileCounts() async throws {
        let from = transfers[1].block - 100
        for refusalsExpire in [false, true] {
            now += 3_600
            pass(1)
            publicEndpoints(logs: transfers)
            let wide = scanRequest(from: from, to: from + 39_999)
            let before = await source(wide)
            XCTAssertEqual(before, .direct)
            let respond = transport.respond
            transport.respond = { [unowned self] host, from, to in
                host == "full.example" ? .success(result([Any]())) : respond(host, from, to)
            }
            let asked = transport.hits("full.example")
            transport.delays = ["full.example": .milliseconds(300)]
            async let answer = source(wide)
            while transport.hits("full.example") == asked { await Task.yield() }
            transport.delays = [:]
            if refusalsExpire {
                now += LogRangeMemory.capTTL + 1
            } else {
                let narrow = await source(scanRequest(from: from, to: from + 4_999))
                XCTAssertNil(narrow)
            }
            let tier = await answer
            XCTAssertNil(tier, "\(refusalsExpire)")
        }
    }

    /// Two rounds that answer differently are a disagreement, for a wider
    /// span too.
    func testRoundsThatDisagree() async throws {
        let from = transfers[1].block - 100
        bundle.chainStore.updateRPCURLs(forChainID: gnosis, ["a", "b", "c", "d"].map { "https://\($0).example" })
        transport.respond = { [unowned self] host, _, _ in
            switch host {
            case "a.example" where transport.hits(host) == 1: .success(result([rpcLog(transfers[1])]))
            case "a.example": .failure(RPCError.httpStatus(400))
            case "d.example": .success(result([Any]()))
            default: .success(rpcError(-32701, "exceed maximum block range: 100"))
            }
        }
        for to in [from + 4_999, from + 39_999] {
            let response = try await serve(scanRequest(from: from, to: to))
            XCTAssertNil(response["result"], "\(response)")
        }
    }

    /// Whatever the user set: three answers wanted and the third missing,
    /// or "Direct RPC" read first. The one that lists the transfer answers
    /// last, and the one that is down is out of the pool the second time.
    func testDisagreementIsNeverSettledWhateverThePolicy() async throws {
        let from = transfers[1].block - 100
        let scan = scanRequest(from: from, to: from + 4_999)
        transport.delays = ["capped.example": .milliseconds(60)]
        for policy in [
            ChainAccessPolicy(readOrder: [.quorum, .direct], broadcastOrder: [.direct], quorumK: 3, quorumM: 3),
            ChainAccessPolicy(readOrder: [.direct, .quorum], broadcastOrder: [.direct], quorumK: 3, quorumM: 2),
        ] {
            bundle.registry.policyOverrides[gnosis] = policy
            router = ChainDataRouter(registry: bundle.registry, transport: transport.closure, clock: { [unowned self] in now })
            bridge = AntChainBridge(router: router)
            transport.respond = { [unowned self] host, _, _ in
                switch host {
                case "full.example": .success(result([Any]()))
                case "capped.example": .success(result([rpcLog(transfers[1])]))
                default: .failure(URLError(.cannotConnectToHost))
                }
            }
            for _ in 0..<2 {
                let response = try await serve(scan)
                XCTAssertNil(response["result"], "\(response)")
            }
        }
        // Agreeing answers are a quorum's, also with "Direct RPC" first.
        now += LogRangeMemory.cooldown
        publicEndpoints(logs: transfers)
        let tier = await source(scan)
        XCTAssertEqual(tier, .quorum)
    }

    /// Whoever wants three to agree gets one endpoint's word where the other
    /// two have refused, as everyone does, and none where two can answer.
    func testAStricterUser() async throws {
        bundle.registry.policyOverrides[gnosis] = ChainAccessPolicy(
            readOrder: [.quorum, .direct], broadcastOrder: [.direct], quorumK: 3, quorumM: 3
        )
        publicEndpoints(logs: transfers)
        let wide = try await serve(scanRequest(from: deployBlock, to: head))
        XCTAssertEqual((wide["result"] as? [Any])?.count, 2, "\(wide)")
        let from = transfers[1].block - 100
        for _ in 0..<2 {
            let response = try await serve(scanRequest(from: from, to: from + 4_999))
            XCTAssertNil(response["result"], "\(response)")
        }
    }

    /// Three of five: as many as were asked for decide, also when two that
    /// agree on less were faster, and nobody does where they can't be had and
    /// the rest disagree.
    func testTheMajorityTheUserAskedForDecides() async throws {
        bundle.chainStore.updateRPCURLs(forChainID: gnosis, ["a", "b", "c", "d", "e"].map { "https://\($0).example" })
        bundle.registry.policyOverrides[gnosis] = ChainAccessPolicy(
            readOrder: [.quorum, .direct], broadcastOrder: [.direct], quorumK: 5, quorumM: 3
        )
        let from = transfers[1].block - 100
        transport.delays = ["c.example": .milliseconds(30), "d.example": .milliseconds(30), "e.example": .milliseconds(30)]
        for isDown in [false, true] {
            transport.respond = { [unowned self] host, _, _ in
                switch host {
                case "a.example", "b.example": .success(result([Any]()))
                case "c.example" where isDown: .failure(URLError(.cannotConnectToHost))
                default: .success(result([rpcLog(transfers[1])]))
                }
            }
            for _ in 0..<2 {
                let response = try await serve(scanRequest(from: from, to: from + 4_999))
                XCTAssertEqual((response["result"] as? [Any])?.count, isDown ? nil : 1, "\(response)")
            }
        }
    }

    /// The lone endpoint left must not settle a span two have served,
    /// also while the failed one is quarantined and out of the pool.
    func testVerifiableSpanStaysVerifiedWhileAMemberIsDown() async throws {
        publicEndpoints(logs: transfers)
        let from = transfers[1].block - 100
        let verified = try await serve(scanRequest(from: from, to: from + 4_999))
        XCTAssertNotNil(verified["result"], "\(verified)")
        publicEndpoints(logs: [], down: ["capped.example"])
        for _ in 0..<2 {
            let response = try await serve(scanRequest(from: from, to: from + 4_999))
            XCTAssertNil(response["result"], "\(response)")
        }
        // Nobody knows yet whether it serves a wider one.
        let wide = scanRequest(from: deployBlock, to: head)
        let early = try await serve(wide)
        XCTAssertNil(early["result"], "\(early)")
        // Once it has refused that, it may be down.
        pass(60)
        publicEndpoints(logs: transfers)
        _ = try await serve(wide)
        publicEndpoints(logs: transfers, down: ["capped.example"])
        let settled = try await serve(wide)
        XCTAssertEqual((settled["result"] as? [Any])?.count, 2, "\(settled)")
    }

    /// The others refuse a wide span, and have what one leaves out of a
    /// narrow one. They sit out for a while after the refusal.
    func testARefusedWideSpanSaysNothingAboutANarrowOne() async throws {
        let from = transfers[1].block - 50
        transport.respond = { [unowned self] host, from, to in
            guard host != "full.example" else { return .success(result([Any]())) }
            return to - from >= 100 ? .failure(RPCError.httpStatus(400)) : .success(result([rpcLog(transfers[1])]))
        }
        let wide = try await serve(scanRequest(from: from, to: from + 4_999))
        XCTAssertNotNil(wide["result"], "nobody else serves it: \(wide)")
        for _ in 0..<2 {
            let narrow = try await serve(scanRequest(from: from, to: from + 99))
            XCTAssertNil(narrow["result"], "\(narrow)")
        }
        pass(60)
        let later = try await serve(scanRequest(from: from, to: from + 99))
        XCTAssertEqual((later["result"] as? [Any])?.count, 1, "\(later)")
    }

    /// Neither a throttle nor a timeout is a refusal of the span, and one
    /// that nobody has asked hasn't refused anything.
    func testWhoeverCouldSayOtherwiseIsWaitedFor() async throws {
        let from = transfers[1].block - 100, scan = scanRequest(from: from, to: from + 39_999)
        bundle.chainStore.updateRPCURLs(forChainID: gnosis, ["a", "b", "c", "d"].map { "https://\($0).example" })
        for other in [
            .success(rpcError(-32005, "limit exceeded")), .success(rpcError(-32000, "query timeout exceeded")),
            .failure(URLError(.timedOut)), .failure(RPCError.httpStatus(429)), .failure(RPCError.httpStatus(503)),
        ] as [Result<Data, Error>] {
            router = ChainDataRouter(registry: bundle.registry, transport: transport.closure, clock: { [unowned self] in now })
            bridge = AntChainBridge(router: router)
            now += 3_600
            transport.respond = { [unowned self] host, _, _ in
                switch host {
                case "a.example": .success(result([Any]()))
                case "d.example": .success(result([rpcLog(transfers[1])]))
                default: other
                }
            }
            for _ in 0..<2 {
                let response = try await serve(scan)
                XCTAssertNil(response["result"], "\(other): \(response)")
            }
        }
    }

    /// A provider that refuses more than it did before may serve what it
    /// refused then.
    func testAWiderRefusalDoesNotRenewANarrowerOne() async throws {
        let url = try XCTUnwrap(URL(string: "https://a.example")), memory = LogRangeMemory(clock: { [unowned self] in now })
        func refuses(_ span: Int) -> Bool { memory.refuses(chainID: gnosis, url: url, span: span) }
        func refuse(_ span: Int) throws {
            let params: [Any] = [["fromBlock": LogScanRange.hex(1), "toBlock": LogScanRange.hex(span)]]
            let options = AntChainBridge.logScanOptions(params: params)
            let range = try XCTUnwrap(LogScanRange(
                method: "eth_getLogs", params: params, capOf: try XCTUnwrap(options.rangeCapOf), rank: options.rankError ?? { _ in .hint }
            ))
            memory.noteFailure(chainID: gnosis, url: url, range: range, error: RPCError.httpStatus(400))
        }
        try refuse(40_000)
        now += LogRangeMemory.capTTL - 10
        try refuse(80_000)
        XCTAssertTrue(refuses(40_000))
        now += 20
        XCTAssertFalse(refuses(40_000))
        // The same again, or less, does.
        try refuse(40_000)
        now += LogRangeMemory.capTTL - 10
        try refuse(30_000)
        now += 20
        XCTAssertTrue(refuses(30_000))
        XCTAssertFalse(refuses(29_999))

        // Nor does a narrower answer renew a wider one.
        func serves(_ span: Int) -> Bool { memory.hasServed(chainID: gnosis, url: url, span: span) }
        memory.noteAnswer(chainID: gnosis, url: url, span: 10_000)
        XCTAssertTrue(refuses(30_000), "it says nothing of a wider one")
        now += LogRangeMemory.capTTL - 10
        memory.noteAnswer(chainID: gnosis, url: url, span: 5_000)
        XCTAssertTrue(serves(10_000))
        XCTAssertFalse(serves(10_001))
        now += 20
        XCTAssertTrue(serves(5_000))
        XCTAssertFalse(serves(5_001))
    }

    /// One that finds a scan too wide still answers everything else.
    func testAWideScanTakesNobodyOffTheOtherReads() async throws {
        bundle.registry.policyOverrides[gnosis] = ChainAccessPolicy(
            readOrder: [.quorum, .direct], broadcastOrder: [.direct], quorumK: 3, quorumM: 3
        )
        publicEndpoints(logs: transfers)
        _ = try await serve(scanRequest(from: deployBlock, to: head))
        transport.respond = { [unowned self] _, _, _ in .success(result("0x1")) }
        let read = try await router.request(chainID: gnosis, method: "eth_blockNumber", params: [])
        XCTAssertEqual(read.source, .quorum)
    }

    /// A span the quorum served, before a provider lowered its limit. For a
    /// while the scan goes on in the spans both serve.
    func testLoweredLimitGivesUpTheSpan() async throws {
        transport.respond = { [unowned self] host, from, to in
            host == "free.example" ? .failure(RPCError.httpStatus(400))
                : .success(result(transfers.filter { $0.block >= from && $0.block <= to }.map(rpcLog)))
        }
        let from = transfers[1].block - 100
        let before = await source(scanRequest(from: from, to: from + 39_999))
        XCTAssertEqual(before, .quorum)
        publicEndpoints(logs: transfers)
        let soon = try await serve(scanRequest(from: from, to: from + 39_999))
        XCTAssertTrue(refusal(soon)?.message.contains("query exceeds max block range 10000") == true, "\(soon)")
        pass(LogRangeMemory.capTTL + 1)
        let later = await source(scanRequest(from: from, to: from + 39_999))
        XCTAssertEqual(later, .direct)
    }

    /// The one that serves everything is waited for, also for a span that
    /// one of the others serves.
    func testFullHistoryEndpointDownIsWaitedFor() async throws {
        publicEndpoints(logs: transfers, down: ["full.example"])
        let from = transfers[1].block - 100
        let scans = [(deployBlock, head), (from, from + 39_999), (from, from + 9_999)].map { scanRequest(from: $0, to: $1) }
        for scan in scans {
            let response = try await serve(scan)
            XCTAssertNil(response["result"], "\(response)")
        }
        pass(60)
        publicEndpoints(logs: transfers)
        let whole = try await serve(scans[0])
        XCTAssertEqual((whole["result"] as? [Any])?.count, 2, "\(whole)")
        // Nobody has asked the free one for so many blocks, and it sits out.
        let middle = try await serve(scans[1])
        XCTAssertTrue(refusal(middle)?.message.contains("query exceeds max block range 10000") == true, "\(middle)")
        let narrow = try await serve(scans[2])
        XCTAssertEqual((narrow["result"] as? [Any])?.count, 1, "\(narrow)")
    }

    func testEveryEndpointDownIsNoRangeLimit() async throws {
        publicEndpoints(logs: transfers, down: ["full.example", "capped.example", "free.example"])
        let response = try await serve(scanRequest(from: deployBlock, to: head))
        let reply = try XCTUnwrap(refusal(response), "\(response)")
        XCTAssertFalse(AntLogScanErrors.antShrinksOn(reply.message), reply.message)
    }

    // MARK: - Scans only a quorum may answer

    /// The postage contract's logs, or the wallet scan where the user took
    /// "one server" out of Gnosis's read order.
    func testOtherScansNeverTakeOneEndpointsWord() async throws {
        publicEndpoints(logs: transfers)
        let batches = scanRequest(from: deployBlock, to: head, address: postage, topics: [batchCreatedTopic])
        let response = try await serve(batches)
        XCTAssertEqual(refusal(response)?.code, -32005, "\(response)")

        bundle.registry.policyOverrides[gnosis]?.readOrder = [.quorum]
        let wallet = try await serve(scanRequest(from: deployBlock, to: head))
        XCTAssertEqual(refusal(wallet)?.code, -32005, "\(wallet)")
    }

    func testOnlyOneWalletsTransfersAreAWalletScan() {
        let base: [String: Any] = ["address": xbzz, "topics": [transferTopic, padded(sender)], "fromBlock": "0x1", "toBlock": "0x2"]
        func matches(_ change: (inout [String: Any]) -> Void) -> Bool {
            var filter = base
            change(&filter)
            return AntChainBridge.isWalletScan([filter])
        }
        XCTAssertTrue(matches { _ in })
        XCTAssertFalse(matches { $0["address"] = postage })
        XCTAssertFalse(matches { $0["address"] = [xbzz] })
        XCTAssertFalse(matches { $0["topics"] = [transferTopic] })
        XCTAssertFalse(matches { $0["topics"] = [transferTopic, NSNull()] })
        XCTAssertFalse(matches { $0["topics"] = [transferTopic, NSNull(), padded(sender)] })
        XCTAssertFalse(matches { $0["topics"] = [batchCreatedTopic, padded(sender)] })
        XCTAssertFalse(matches { $0["topics"] = [transferTopic, "0x" + String(repeating: "f", count: 64)] })
        XCTAssertFalse(matches { $0["toBlock"] = "latest" })
        XCTAssertFalse(matches { $0["fromBlock"] = nil })
        XCTAssertFalse(AntChainBridge.isWalletScan([]))
    }

    func testCapsAreLearnedAndAntIsToldTheWidestVerifiableSpan() async throws {
        bundle.registry.policyOverrides[gnosis]?.readOrder = [.quorum]
        publicEndpoints(logs: transfers)
        let wide = try await serve(scanRequest(from: deployBlock, to: head))
        XCTAssertTrue(refusal(wide)?.message.contains("query exceeds max block range 50000") == true, "\(wide)")
        XCTAssertEqual(asked(), ["capped", "free", "full"])

        // The node behind the gateway names its own, smaller cap.
        let from = transfers[0].block - 100
        let middle = try await serve(scanRequest(from: from, to: from + 49_999))
        XCTAssertTrue(refusal(middle)?.message.contains("query exceeds max block range 10000") == true, "\(middle)")
        _ = asked()

        let refused = try await serve(scanRequest(from: from, to: from + 24_999))
        XCTAssertEqual(refusal(refused)?.code, -32005)
        XCTAssertEqual(asked(), [], "no endpoint is asked for a span no quorum can serve")

        let narrow = try await serve(scanRequest(from: from, to: from + 9_999))
        XCTAssertEqual((narrow["result"] as? [Any])?.count, 1, "\(narrow)")
    }

    func testLearnedCapExpires() async throws {
        publicEndpoints(logs: [])
        _ = try await serve(scanRequest(from: deployBlock, to: head))
        let capped = try XCTUnwrap(URL(string: "https://capped.example"))
        XCTAssertEqual(router.logRanges.servableSpan(chainID: gnosis, url: capped), 50_000)
        now += LogRangeMemory.capTTL + 1
        XCTAssertEqual(router.logRanges.servableSpan(chainID: gnosis, url: capped), .max)
    }

    /// Async: a main-actor object freed at the end of a synchronous test
    /// trips the runner's malloc check.
    func testEndpointThatHungSitsOutForTheCooldown() async {
        let memory = LogRangeMemory(clock: { [unowned self] in now })
        let url = URL(string: "https://slow.example")!
        let range = LogScanRange(
            method: "eth_getLogs", params: [["fromBlock": "0x1", "toBlock": "0x100"]],
            capOf: { AntLogScanErrors.rangeCap($0) }, rank: { AntLogScanErrors.rank($0) }
        )!
        memory.noteFailure(chainID: gnosis, url: url, range: range, error: URLError(.timedOut))
        XCTAssertEqual(memory.servableSpan(chainID: gnosis, url: url), 0)
        now += LogRangeMemory.cooldown + 1
        XCTAssertEqual(memory.servableSpan(chainID: gnosis, url: url), .max)
        memory.noteFailure(chainID: gnosis, url: url, range: range, error: WalletRPC.Error.rpc(code: -32005, message: "limit exceeded"))
        XCTAssertNil(memory.entry(chainID: gnosis, url: url)?.refusedFrom, "a reply that may be a throttle is not learned from")
    }
}
