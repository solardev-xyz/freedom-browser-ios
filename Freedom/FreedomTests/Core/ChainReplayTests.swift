@testable import Colibri
@testable import CoreKit
@testable import Freedom
import MyotisKit
import Synchronization
import XCTest

/// The reads recorded for freedom-core (`vectors/chain-replay.json` there,
/// copied as it is), through the app: the user's settings, the real engine,
/// the app's own requests and what it hands on. The engine's own replay
/// checks what it asks and concludes; this checks that the app tells it the
/// right things, does what it asks for, and understands it.
///
/// It runs in real time, so only what took about a second or less is here.
@MainActor
final class ChainReplayTests: XCTestCase {
    private let world = RecordedChains()
    private var stack: ChainStackBundle!
    private var light: LightClientOfRecord!
    private var profile: URL!

    override func setUp() async throws {
        stack = try ChainStackBundle()
        light = LightClientOfRecord(world)
        profile = .temporaryDirectory.appending(path: "chains-\(UUID().uuidString)")
        for network in [MyotisNetwork.mainnet, .gnosis] { stack.settings.setMyotisNetworkEnabled(network, true) }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: profile)
    }

    func testEveryRecordedRead() async throws {
        let scenarios = try ChainRecording.load().filter(\.isForTheApp)
        XCTAssertGreaterThan(scenarios.count, 180)
        let only = ProcessInfo.processInfo.environment["CHAIN_REPLAY"]
        XCTAssertTrue(only == nil || scenarios.contains { $0.id == only }, "no such read")
        for scenario in scenarios where only == nil || scenario.id == only {
            try await replay(scenario)
        }
    }

    /// What the engine learns in one is nothing to the next, so each has an
    /// engine of its own.
    private func replay(_ scenario: ChainRecording.Scenario) async throws {
        configure(scenario.world)
        let shell = CoreShell(
            settings: stack.settings, myotis: light, prover: ProverOfRecord(world),
            http: StubHTTP.client { [world] in await world.http($0, $1) }
        )
        let runtime = CoreRuntime(shell: shell, root: profile)
        let chain = CoreChain(
            runtime: runtime, setups: Derived { [stack] in ChainSetup.all(in: stack!.chainStore, stack!.settings) },
            myotis: light
        )
        _ = try await runtime.run()
        let start = ContinuousClock.now
        for (index, step) in scenario.steps.enumerated() {
            try await Task.sleep(until: start + .milliseconds(step.at))
            world.begin(scenario.io.filter { $0.step == index })
            let reads = step.calls.map { call in
                Task { () -> Outcome in
                    try? await Task.sleep(for: .milliseconds(call.at ?? 0))
                    let read = Task { try await chain.read(call.ask) }
                    if let end = call.abort_at {
                        Task {
                            try? await Task.sleep(for: .milliseconds(end - (call.at ?? 0)))
                            read.cancel()
                        }
                    }
                    return Outcome(await read.result)
                }
            }
            for (read, result) in zip(reads, step.results) {
                let seen = await read.value
                XCTAssertEqual(seen, Outcome(recorded: result), "\(scenario.id), step \(index)")
            }
        }
        XCTAssertEqual(world.misses, [], scenario.id)
        try await runtime.run().session.close()
    }

    /// The recorded browser's settings as this one's.
    private func configure(_ recorded: JSONValue) {
        for (id, isMainnet) in [(Chain.gnosisID, false), (Chain.mainnetID, true)] {
            let light = recorded["myotis"]?["\(id)"]
            self.light.ready[UInt64(id)] = light?["ready"]?.isTrue == true
            world.blocks[isMainnet ? 1 : 100] = light?["status"]?["optimisticBlockNumber"]?.number.map { Int($0) }
            guard let chain = recorded["chains"]?["\(id)"] else { continue }
            stack.chainStore.updateRPCURLs(forChainID: id, chain["rpc"]?.array?.compactMap(\.string) ?? [])
            var policy = ChainAccessPolicy.default(forChainID: id)
            func sources(_ order: String) -> [ChainSource]? {
                chain["network"]?["access"]?[order]?.array?.compactMap { $0.string.flatMap(ChainSource.init(rawValue:)) }
            }
            policy.readOrder = sources("readOrder") ?? policy.readOrder
            policy.broadcastOrder = sources("broadcastOrder") ?? policy.broadcastOrder
            let quorum = chain["network"]?["quorum"]
            policy.quorumK = quorum?["k"]?.number.map { Int($0) } ?? policy.quorumK
            policy.quorumM = quorum?["m"]?.number.map { Int($0) } ?? policy.quorumM
            policy.quorumTimeoutMs = quorum?["timeoutMs"]?.number.map { Int($0) } ?? policy.quorumTimeoutMs
            stack.chainStore.updatePolicy(forChainID: id, policy)
        }
    }
}

// MARK: - The recording

nonisolated private struct ChainRecording: Decodable {
    let scenarios: [Scenario]

    struct Scenario: Decodable, Sendable {
        let id: String
        let world: JSONValue
        let steps: [Step]
        let io: [Exchange]
        let deviation: String?
    }

    struct Step: Decodable, Sendable {
        let at: Double
        let calls: [Call]
        let results: [Result]
        let driver, events: JSONValue?
    }

    struct Call: Decodable, Sendable {
        struct Options: Decodable { let excludeSources: [String]?; let directTimeoutMs, rankError: JSONValue? }

        let fn: String
        let chain: Int
        let method, params_json, origin, profile: String?
        let background: Bool?
        let options: Options?
        let at, abort_at: Double?
    }

    struct Entry: Decodable, Sendable { let key: String; let json: String? }

    struct Result: Decodable, Sendable {
        struct Thrown: Decodable { let name, message_json: String; let props: [Entry] }

        let value: [Entry]?
        let thrown: Thrown?
        let settled: Double?
    }

    struct Exchange: Decodable, Sendable {
        struct Repeat: Decodable { let head, unit, tail: String; let count: Int }

        struct Answer: Decodable {
            let status: Int?
            let body, payload_json, result_json: String?
            let body_repeat: Repeat?
            let result_undefined: Bool?
            let thrown: Result.Thrown?
        }

        let step: Int
        let t: Double
        var end: Double?
        let kind: String
        let url, op, method, body, params_json: String?
        let chain: Int?
        let outcome: String?
        let answer: Answer?
    }

    static func load() throws -> [Scenario] {
        final class Here {}
        let url = try XCTUnwrap(Bundle(for: Here.self).url(forResource: "chain-replay", withExtension: "json"))
        return try JSONDecoder().decode(ChainRecording.self, from: Data(contentsOf: url)).scenarios
    }
}

nonisolated private extension ChainRecording.Scenario {
    /// Fee quotes and broadcasts are other methods, with tests of their own.
    /// The rest is what this browser has no settings for, or does otherwise.
    var isForTheApp: Bool {
        let calls = steps.flatMap(\.calls)
        let isSlow = steps.contains { step in step.results.contains { step.at + ($0.settled ?? 0) > 1200 } }
        let isUsual = calls.allSatisfy {
            $0.fn == "request" && $0.options?.directTimeoutMs == nil && $0.options?.rankError == nil
                && [Chain.mainnetID, Chain.gnosisID].contains($0.chain) && $0.params_json?.first == "["
        }
        let isOdd = io.contains {
            // Colibri isn't asked about a transaction here.
            $0.kind == "myotis-status" || $0.answer?.result_undefined != nil
                || $0.op == "request" && $0.params_json?.contains(/eth_getTransaction(ByHash|Receipt)/) == true
        }
        return !isSlow && isUsual && !isOdd && deviation == nil && world["sourceList"] == nil
            && steps.allSatisfy { $0.driver == nil && $0.events == nil } && !Self.different.contains(id)
    }

    private static let different: Set<String> = [
        // Servers that agree on a refusal count, which the recorded browser
        // didn't do (0005, `revert-agreement`).
        "cancel-quorum-reverts-aggregate", "boundary-quorum-reverts-one-answer",
        // There is always a prover here.
        "boundary-order-duplicates-and-unknown", "tx-lookup-caller-exclusions-named",
        // The app's light client and its prover say less about a failure.
        "boundary-myotis-not-running-last-error", "boundary-myotis-state-changed-last-error",
        "boundary-myotis-queue-full-last-error", "boundary-colibri-revert-capacity",
        "boundary-adaptive-capacity-failure-kind",
        // Two equal requests at once, and an answer that comes with the end of
        // the round it is for: which is first is chance.
        "boundary-adaptive-capacity-survives-success", "ant-direct-lowered-cap",
        // 1e400 is null to JavaScript and nothing to Swift.
        "boundary-agreement-number-spellings",
        // 50 MB, in five seconds: a debug build is too slow.
        "boundary-html-8mib-through-quorum",
    ]
}

nonisolated private extension ChainRecording.Call {
    var ask: ChainAsk {
        ChainAsk(
            chainID: chain, method: method ?? "", params: params_json.flatMap(JSONValue.init(text:))?.array ?? [],
            page: origin, isBackground: background == true, isSwarmLogScan: profile == "ant_scan",
            excluded: options?.excludeSources?.compactMap(ChainSource.init(rawValue:)) ?? []
        )
    }
}

/// What a read came to.
nonisolated private struct Outcome: Equatable, CustomStringConvertible {
    var what: String
    var value: JSONValue?

    var description: String { "\(what) \(value.map { "\($0)".prefix(300).description } ?? "")" }

    static func == (a: Self, b: Self) -> Bool { a.what == b.what && a.value == b.value }

    init(_ result: Result<ChainAnswer, any Error>) {
        switch result {
        case .success(let answer):
            what = "\(answer.source.rawValue), \(answer.isVerified ? "verified" : "unverified")"
            value = JSONValue(text: String(decoding: answer.json, as: UTF8.self))
        case .failure(is CancellationError): what = "cancelled"
        case .failure(let failure as ChainFailure):
            what = "\(failure.code.map { "\($0) " } ?? "")\(failure.message)"
            value = failure.data
        case .failure(let error): what = "\(error)"
        }
    }

    init(recorded result: ChainRecording.Result) {
        func json(_ entries: [ChainRecording.Entry], _ key: String) -> JSONValue? {
            entries.first { $0.key == key }?.json.flatMap(JSONValue.init(text:))
        }
        if let entries = result.value {
            what = "\(json(entries, "source")?.string ?? "?"), \(json(entries, "verified")?.isTrue == true ? "verified" : "unverified")"
            // A server that answers without a result has said null here.
            value = entries.contains { $0.key == "result" && $0.json != nil } ? json(entries, "result") : .null
        } else if let thrown = result.thrown {
            let code = json(thrown.props, "code")?.number.map { "\(Int($0)) " } ?? ""
            what = thrown.name == "AbortError" ? "cancelled" : code + (JSONValue(text: thrown.message_json)?.string ?? "?")
            value = json(thrown.props, "data")
            if value == .null { value = nil }
        } else {
            what = "?"
        }
    }
}

// MARK: - The recorded world

/// The servers, prover and light client of one recorded step: each request
/// gets the answer the recorded one got, as long after it. Those that came
/// at the same time come one after the other here: first what failed, as
/// there was nothing to read, then the answers in the recorded order.
nonisolated private final class RecordedChains: Sendable {
    private struct State {
        var exchanges: [ChainRecording.Exchange] = []
        var misses: [String] = []
        var blocks: [Int: Int] = [:]
    }

    private let state = Mutex(State())

    /// What was asked for that nobody had recorded.
    var misses: [String] { state.withLock(\.misses) }

    /// The light client's block on each chain.
    var blocks: [Int: Int] {
        get { state.withLock(\.blocks) }
        set { state.withLock { $0.blocks = newValue } }
    }

    func begin(_ exchanges: [ChainRecording.Exchange]) {
        var exchanges = exchanges
        var taken: [Double: Double] = [:]
        for hasFailed in [true, false] {
            for index in exchanges.indices where (exchanges[index].outcome == "failed") == hasFailed {
                guard let end = exchanges[index].end else { continue }
                exchanges[index].end = end + taken[end, default: 0]
                taken[end, default: 0] += 5
            }
        }
        state.withLock { [exchanges] in ($0.exchanges, $0.misses) = (exchanges, []) }
    }

    /// Nil when nobody waits for it any more, or it was never answered.
    private func answer(
        _ note: String, _ fits: (ChainRecording.Exchange) -> Bool
    ) async -> ChainRecording.Exchange.Answer? {
        let found = state.withLock { state -> ChainRecording.Exchange? in
            guard let at = state.exchanges.firstIndex(where: fits) else {
                state.misses.append(note)
                return nil
            }
            return state.exchanges.remove(at: at)
        }
        guard let found else { return nil }
        // One that was given up is held until this one is too.
        let time = found.answer == nil ? 60_000 : (found.end ?? found.t) - found.t
        guard (try? await Task.sleep(for: .milliseconds(time))) != nil else { return nil }
        return found.answer
    }

    func http(_ request: URLRequest, _ body: Data) async -> StubHTTP.Answer? {
        let ask = JSONValue(text: String(decoding: body, as: UTF8.self))
        let address = request.url!.absoluteString
        let found = await answer("\(address) \(ask?["method"]?.string ?? "?") \(ask?["params"] ?? .null)") {
            guard $0.kind == "rpc", $0.url.flatMap(URL.init(string:)) == request.url else { return false }
            let recorded = $0.body.flatMap(JSONValue.init(text:))
            return recorded?["method"] == ask?["method"] && recorded?["params"] == ask?["params"]
        }
        guard let found, let status = found.status else { return nil }
        let text = found.body ?? found.body_repeat.map { $0.head + String(repeating: $0.unit, count: $0.count) + $0.tail } ?? ""
        return .init(status, text.replacing(/"id":\d+/, with: "\"id\":\(Int(ask?["id"]?.number ?? 0))"))
    }

    /// The light client's own JSON, with the block that the recorded browser
    /// asked it for separately.
    func read(_ chain: Int, _ op: String, _ params: JSONValue) async -> String? {
        let found = await answer("\(chain) \(op) \(params)") {
            guard $0.kind == "verified-op", $0.op == op, $0.chain == chain,
                  var recorded = $0.params_json.flatMap(JSONValue.init(text:)) else { return false }
            if case .object(var members) = recorded {
                members["block"] = nil
                recorded = .object(members)
            }
            return recorded == params
        }
        guard case .object(var payload)? = found?.payload_json.flatMap(JSONValue.init(text:)) else { return nil }
        payload["blockNumber"] = blocks[chain].map { .number(Double($0)) }
        return (try? JSONEncoder().encode(JSONValue.object(payload))).map { String(decoding: $0, as: UTF8.self) }
    }

    func prove(_ chain: Int, _ method: String, _ params: String) async throws -> Data {
        let asked = JSONValue(text: params)
        let found = await answer("\(chain) colibri \(method) \(params)") {
            guard $0.kind == "verified-op", $0.op == "request", $0.chain == chain,
                  let recorded = $0.params_json.flatMap(JSONValue.init(text:)) else { return false }
            return recorded["method"]?.string == method && recorded["params"] == asked
        }
        try Task.checkCancellation()
        if let result = found?.result_json { return Data(result.utf8) }
        let thrown = found?.thrown
        let data = thrown?.props.first { $0.key == "data" }?.json.flatMap(JSONValue.init(text:))?.string
        if thrown?.props.contains(where: { $0.key == "code" && $0.json == "3" }) == true, let data {
            throw ColibriError.revert(data: data)
        }
        throw ColibriError.rpcError(thrown.flatMap { JSONValue(text: $0.message_json)?.string } ?? "")
    }
}

@MainActor
private final class LightClientOfRecord: LightClient {
    var ready: [UInt64: Bool] = [:]
    private let world: RecordedChains

    init(_ world: RecordedChains) { self.world = world }

    func isReady(chainId: UInt64) -> Bool { ready[chainId] == true }
    func prove(chainId _: UInt64, to _: String, data _: String) async -> MyotisCallOutcome { .error("") }
    func sendRawTransaction(chainId _: UInt64, rawHex _: String) async -> MyotisBroadcastOutcome { .notRunning }

    func read(chainId: UInt64, _ read: MyotisRead) async -> String? {
        let (op, params): (String, [String: JSONValue]) = switch read {
        case .account(let address): ("account", ["address": .string(address)])
        case .code(let address): ("code", ["address": .string(address)])
        case .storage(let address, let slot): ("storage", ["address": .string(address), "slot": .string(slot)])
        case .call(let transaction): ("call_tx", ["tx": JSONValue(text: transaction) ?? .null])
        case .gas(let transaction): ("estimate_tx", ["tx": JSONValue(text: transaction) ?? .null])
        case .fees: ("fee", [:])
        }
        return await world.read(Int(chainId), op, .object(params))
    }
}

@MainActor
private final class ProverOfRecord: StateProver {
    private let world: RecordedChains

    init(_ world: RecordedChains) { self.world = world }

    func prove(chainID: Int, method: String, params: String) async throws -> Data {
        try await world.prove(chainID, method, params)
    }
}
