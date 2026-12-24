@testable import CoreKit
@testable import Freedom
import MyotisKit
import SwiftData
import XCTest

/// Every name lookup recorded for freedom-core, through the app: the user's
/// settings, the real engine, the app's own requests and what it shows. The
/// engine's own replay checks what it asks and concludes; this checks that
/// the app tells it the right things, does what it asks for, and
/// understands it.
///
/// It runs in real time, so only what took about a second or less is here.
/// Nor is what needs limits that only the engine's own tests can set.
@MainActor
final class NamingReplayTests: XCTestCase {
    private var world: RecordedWorld!
    private var light: RecordedLightClient!
    private var stack: ChainStackBundle!
    private var runtime: CoreRuntime!
    private var resolver: NameResolver!
    private var profile: URL!

    override func setUp() async throws {
        world = RecordedWorld()
        light = RecordedLightClient(world)
        stack = try ChainStackBundle()
        profile = .temporaryDirectory.appending(path: "naming-\(UUID().uuidString)")
        start()
    }

    private func start() {
        let shell = CoreShell(
            settings: stack.settings, myotis: light, prover: ScriptedProver(),
            http: StubHTTP.client { [world] in await world!.http($0, $1) },
            gateway: { [world] url, body, _ in try await world!.gateway(url, body) }
        )
        runtime = CoreRuntime { [world, profile] endpoints, _ in
            let files = CoreProfile(root: profile!, swarmFolder: profile!.appending(path: "swarm"), hasOldApp: true)
            return try await CoreSession.open(
                files, appVersion: "test", handlers: shell.handlers(endpoints)
            ) { events in
                OverheardLink(engine: try CoreEngine.open(files, log: { _ in }) { event in
                    world!.engineSays(event, endpoints)
                    events(event)
                }, world: world!)
            }
        }
        resolver = NameResolver(
            runtime: runtime, settings: stack.settings, chains: stack.chainStore, myotis: light
        )
    }

    override func tearDown() async throws {
        await (try? runtime.run())?.session.close()
        try? FileManager.default.removeItem(at: profile)
    }

    /// The engine's or the app's answer to these is another one on purpose.
    private static let different = [
        // Four errors of a server's own that read alike were an answer once.
        "node-errors-agree", "node-errors-agree-rate-limit-underscore", "node-errors-agree-rate-limit-tab",
        "node-errors-agree-rate-limit-colon",
        // The app follows a server to another one of the same host only.
        "rpc-redirect-chains-share-a-host",
        // The app says which servers are one provider. When that changes, the
        // engine forgets the block they agreed on, and asks for a new one.
        "deviation-random-streams",
        // Not a name the app would ask Tezos for.
        "tezos-invalid-name",
    ]

    func testEveryRecordedLookup() async throws {
        let scenarios = try Recording.named("naming-replay").scenarios.filter {
            $0.duration <= 1200 && $0.world["bounds"] == nil && !Self.different.contains($0.id)
        }
        XCTAssertGreaterThan(scenarios.count, 150)
        let only = ProcessInfo.processInfo.environment["NAMING_REPLAY"]
        XCTAssertTrue(only == nil || scenarios.contains { $0.id == only }, "no such lookup")
        let answers = Task.detached { [world] in await world!.answer() }
        defer { answers.cancel() }
        for scenario in scenarios where only == nil || scenario.id == only {
            if scenario.system == "tezos" {
                // Nothing in the app makes the engine forget what it learned
                // about Tezos.
                try await runtime.run().session.close()
                start()
            }
            await replay(scenario)
        }
    }

    private func replay(_ scenario: Recording.Scenario) async {
        // What happens in between needs room between two answers.
        let pace = scenario.steps.contains { $0.events != nil } ? 4.0 : 1
        world.begin(scenario, pace: pace)
        var recorded = scenario.world
        configure(recorded)
        resolver.invalidate()
        for (index, step) in scenario.steps.enumerated() {
            if let after = step.after { try? await Task.sleep(for: .milliseconds(after * pace)) }
            if let changes = step.world {
                recorded.assign(changes)
                configure(recorded)
            }
            world.begin(step: index)
            for event in step.events ?? [] {
                Task { [light, resolver] in
                    try? await Task.sleep(for: .milliseconds((event["at"]?.number ?? 0) * pace))
                    light!.isReady = event["myotis"]?["ready"]?.isTrue == true
                    resolver!.lightClientChanged(chainId: MyotisNetwork.mainnet.chainId)
                }
            }
            let calls = step.calls ?? step.call.map { [$0] } ?? []
            let lookups = calls.map { call in
                Task {
                    try? await Task.sleep(for: .milliseconds((call.at ?? 0) * pace))
                    return await self.outcome(of: call)
                }
            }
            XCTAssertEqual(calls.count, step.results.count, scenario.id)
            for (call, (lookup, result)) in zip(calls, zip(lookups, step.results)) {
                let seen = await lookup.value
                if let expected = Outcome(recorded: result, of: call) {
                    XCTAssertEqual(seen, expected, "\(scenario.id), step \(index)")
                } else {
                    XCTAssertTrue(seen.what.hasPrefix("failed: "), "\(scenario.id), step \(index): \(seen)")
                }
            }
        }
        XCTAssertEqual(world.misses, [], scenario.id)
    }

    // MARK: - The recorded browser's settings as this one's

    private func configure(_ world: JSONValue) {
        let settings = stack.settings
        let servers = world["endpoints"]?.array?.compactMap(\.string) ?? []
        if world["network"] != nil { stack.chainStore.updateRPCURLs(forChainID: Chain.mainnetID, servers) }
        // The first server is the user's own where a source says so.
        let own = world["sources"]?.array?.first { $0["coverage"]?["1"]?.string == servers.first }?["id"]
        let isOwn = world["sourceList"]?.array?.contains { $0["id"] == own && $0["builtin"]?.isTrue != true } == true
        settings.ensRpcUrl = own != nil && isOwn ? servers.first ?? "" : ""

        let verification = world["network"]?["verification"]
        let order = verification?["order"]?.array?.compactMap { method -> NameMethod? in
            method == .string("direct") ? .direct : method.string.flatMap(NameMethod.init(rawValue:))
        } ?? []
        settings.ensResolutionEnabled = Set(order.isEmpty ? [.myotis, .quorum] : order)
        settings.setResolutionOrder(order)
        settings.ensPreferVerified = !order.isEmpty && verification?["preferVerified"]?.isTrue == true
        if let quorum = world["network"]?["quorum"] {
            settings.ensQuorumK = Int(quorum["k"]?.number ?? 0)
            settings.ensQuorumM = Int(quorum["m"]?.number ?? 0)
            settings.ensQuorumTimeoutMs = Int(quorum["timeoutMs"]?.number ?? 0)
            settings.ensBlockAnchor = quorum["anchor"]?.string.flatMap(BlockAnchor.init(rawValue:)) ?? .latest
            settings.ensBlockAnchorTtlMs = Int(quorum["anchorTtlMs"]?.number ?? 0)
        }
        settings.setMyotisNetworkEnabled(.mainnet, world["myotis"]?["enabled"]?.isTrue == true)
        settings.enableCcipRead = true
        light.isReady = world["myotis"]?["ready"]?.isTrue == true
    }

    // MARK: - What the app makes of it

    private func outcome(of call: Recording.Call) async -> Outcome {
        let subject = call.args?.first?.string ?? ""
        let chain = call.args?.dropFirst().first?.number.map { Int($0) } ?? Chain.mainnetID
        let host = { [world] in world!.role(of: $0) }
        do {
            switch call.fn {
            case "resolveEnsContent", "resolveTezosDomain":
                return Outcome(try await resolver.resolveName(subject), host)
            case "resolveEnsAddress":
                let found = try await resolver.resolveAddress(subject, chainID: chain)
                return Outcome(
                    "address \(found.address.asString().lowercased())\(found.isEthereumFallback ? ", its Ethereum one" : "")",
                    TrustOutcome(found.trust, host)
                )
            case "resolveEnsReverse":
                switch try await resolver.reverseResolve(address: .init(subject), chainID: chain) {
                case .none: return Outcome("no name")
                case .primary(let name, let level): return Outcome("name \(name), \(level)")
                case .claimed(let name): return Outcome("claims \(name ?? "?")")
                case .entered: return Outcome("?")
                }
            default:
                resolver.invalidate()
                return Outcome("done")
            }
        } catch {
            return Outcome(error, host)
        }
    }
}

private extension Recording.Scenario {
    var duration: Double {
        steps.flatMap(\.results).compactMap { $0["settled"]?.number }.max() ?? 0
    }
}

// MARK: - Outcomes

private struct Outcome: Equatable, CustomStringConvertible {
    var what: String
    var trust: TrustOutcome?
    /// The answers of servers that disagree, and whose each is.
    var groups: Set<String> = []

    var description: String { ([what, trust?.description].compactMap(\.self) + groups.sorted()).joined(separator: " | ") }

    init(_ what: String, _ trust: TrustOutcome? = nil, groups: Set<String> = []) {
        (self.what, self.trust, self.groups) = (what, trust, groups)
    }

    init(_ found: NameResolution, _ host: (String) -> String) {
        switch found {
        case .content(let content):
            self.init("\(content.codec.scheme) \(content.contentRef)\(content.basePath) at \(content.uri)", TrustOutcome(content.trust, host))
        case .web(let url, let trust):
            self.init("web \(url)", TrustOutcome(trust, host))
        }
    }

    init(_ error: any Error, _ host: (String) -> String) {
        switch error {
        case ENSResolutionError.notFound(let reason): self.init("nothing: \(reason)")
        case ENSResolutionError.unsupportedCodec(let bytes, let trust):
            self.init("unsupported 0x\(bytes.hexString)", TrustOutcome(trust, host))
        case ENSResolutionError.conflict(let groups, let trust):
            self.init("conflict", TrustOutcome(trust, host), groups: Set(groups.map {
                let answer = $0.value ?? $0.resolvedData.map { "0x\($0.hexString)" } ?? $0.reason.map { "\($0)" } ?? "?"
                return "\(answer) from \($0.hosts.map(host).sorted())"
            }))
        case ENSResolutionError.anchorDisagreement(let largest, let total, let threshold):
            self.init("split \(largest) of \(total), \(threshold) needed")
        case ENSResolutionError.notSupportedOnChain: self.init("not on this chain")
        case ENSResolutionError.failed(let message): self.init("failed: \(message)")
        case TezosDomainsError.notFound(let reason): self.init("nothing: \(reason)")
        case TezosDomainsError.unsupported(let reason): self.init("unsupported: \(reason)")
        case TezosDomainsError.unavailable(let reason): self.init("failed: \(reason)")
        default: self.init("\(error)")
        }
    }

    /// What the app should make of a recorded result. Nil for one with a
    /// message of the ethers library's, which the engine words differently.
    init?(recorded result: JSONValue, of call: Recording.Call) {
        if let thrown = result["thrown"]?.string {
            if let split = thrown.firstMatch(of: /largest bucket (\d+) of (\d+) responses, need ≥(\d+)/) {
                self.init("split \(split.1) of \(split.2), \(split.3) needed")
            } else if thrown.contains("changed repeatedly") {
                self.init("failed: \(CoreNaming.Failure.keptChanging.message)")
            } else {
                self.init("failed: \(thrown)")
            }
            return
        }
        guard let value = result["value"] else { return nil }
        if value["$undefined"] != nil { self.init("done"); return }
        let trust = value["trust"].map(TrustOutcome.init(recorded:))
        let reason = value["reason"]?.string ?? ""
        let error = value["error"]?.string ?? reason
        let groups = Set((value["groups"]?.array ?? []).map { group in
            let reason = group["reason"]?.string.map { Self.reasons[$0] ?? $0 }
            let answer = group["value"]?.string ?? group["resolvedData"]?.string?.lowercased() ?? reason ?? "?"
            return "\(answer) from \((group["urls"]?.array ?? []).compactMap(\.string).sorted())"
        })
        switch (value["type"]?.string, value["success"]?.isTrue) {
        case ("ok", _):
            let uri = value["uri"]?.string ?? ""
            guard let scheme = value["protocol"]?.string, ["bzz", "ipfs", "ipns"].contains(scheme),
                  let content = value["decoded"]?.string
            else { self.init("web \(uri)", trust); return }
            let isTezos = call.fn == "resolveTezosDomain"
            let name = isTezos ? call.args?.first?.string?.lowercased() ?? "" : value["name"]?.string ?? ""
            let isOnlyAName = isTezos || [".eth", ".wei", ".gwei"].contains(where: name.hasSuffix)
            let page = "\(scheme)://\(scheme == "ipns" && !isOnlyAName ? content : name)\(isTezos ? "/" : "")"
            self.init("\(scheme) \(content)\(value["basePath"]?.string ?? "") at \(page)", trust)
        case ("not_found", _): self.init("nothing: \(Self.reasons[reason] ?? reason)")
        case ("unsupported", _):
            if let bytes = value["contentHash"]?.string { self.init("unsupported \(bytes)", trust) } else { self.init("unsupported: \(reason)") }
        case ("conflict", _),
             (nil, false) where reason == "CONFLICT" && value["name"] != nil:
            self.init("conflict", trust, groups: groups)
        case ("error", _): self.init("failed: \(error)")
        case (nil, true):
            if let address = value["address"]?.string, call.fn == "resolveEnsAddress" {
                let isFallback = value["record"]?.string == "ethereum"
                self.init("address \(address.lowercased())\(isFallback ? ", its Ethereum one" : "")", trust)
            } else {
                self.init("name \(value["name"]?.string ?? ""), \(trust?.level ?? "unverified")")
            }
        default:
            switch reason {
            case "NO_ADDRESS": self.init("nothing: emptyAddress")
            case "CHAIN_UNSUPPORTED": self.init("not on this chain")
            case "NO_REVERSE", "CONFLICT": self.init("no name")
            case "UNVERIFIED":
                let isMisleading = value["unverifiedCause"]?.string == "unnormalized"
                self.init("claims \(isMisleading ? "?" : value["claimedName"]?.string ?? "?")")
            default:
                if error.contains("version=6.") { return nil }
                self.init("failed: \(error)")
            }
        }
    }

    private static let reasons = [
        "NO_RESOLVER": "noResolver", "NO_CONTENTHASH": "noContenthash", "EMPTY_CONTENTHASH": "emptyContenthash",
    ]
}

nonisolated private struct TrustOutcome: Equatable, CustomStringConvertible {
    let level, method, system, block: String
    let agreed, dissented, queried: [String]
    let quorum: String

    var description: String { "\(level) by \(method) of \(system) at \(block), \(agreed) not \(dissented) of \(queried), \(quorum)" }

    /// Of servers with the same answer, those that were first agree. Which
    /// they are says nothing where the answer names all that were asked.
    static func == (a: Self, b: Self) -> Bool {
        a.level == b.level && a.method == b.method && a.system == b.system && a.block == b.block && a.quorum == b.quorum
            && a.queried == b.queried && a.dissented == b.dissented && a.agreed.count == b.agreed.count
            && (a.queried.isEmpty ? a.agreed == b.agreed : Set(a.agreed).isSubset(of: a.queried))
    }

    init(_ trust: ENSTrust, _ host: (String) -> String) {
        level = "\(trust.level)"
        method = trust.method.rawValue
        system = trust.system.rawValue
        block = trust.block.map { "\($0.number) \($0.hash)" } ?? "?"
        agreed = trust.agreed.map(host).sorted()
        dissented = trust.dissented.map(host).sorted()
        queried = trust.queried.map(host).sorted()
        quorum = "\(trust.m) of \(trust.k)"
    }

    init(recorded trust: JSONValue) {
        let level = trust["level"]?.string ?? ""
        let (k, m) = (trust["quorum"]?["k"]?.number ?? trust["k"]?.number ?? 1, trust["quorum"]?["m"]?.number ?? trust["m"]?.number ?? 1)
        self.level = level == "user-configured" ? "userConfigured" : level
        system = trust["system"]?.string ?? "?"
        method = trust["method"]?.string == "myotis" ? "myotis"
            : level == "user-configured" ? level : k > 1 ? "quorum" : "direct"
        block = switch trust["block"] {
        case .number(let number)?: "\(Int(number)) "
        case .object(let block)?: "\(Int(block["number"]?.number ?? 0)) \(block["hash"]?.string ?? "")"
        default: "?"
        }
        func hosts(_ key: String) -> [String]? {
            trust[key]?.array?.compactMap(\.string).map { URL(string: $0)?.host() ?? $0 }.sorted()
        }
        agreed = hosts("agreed") ?? []
        dissented = hosts("dissented") ?? []
        queried = hosts("queried") ?? []
        quorum = "\(Int(m)) of \(Int(k))"
    }
}
