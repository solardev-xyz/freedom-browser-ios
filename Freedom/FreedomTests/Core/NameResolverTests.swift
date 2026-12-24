@testable import CoreKit
@testable import Freedom
import SwiftData
import Synchronization
import XCTest

/// Lookups through the real engine with settings that no recorded lookup
/// has: `NamingReplayTests` has those.
@MainActor
final class NameResolverTests: XCTestCase {
    private var stack: ChainStackBundle!
    private var light: ScriptedLightClient!
    private var runtime: CoreRuntime!
    private var resolver: NameResolver!
    private var profile: URL!
    private let network = Network()

    override func setUp() async throws {
        stack = try ChainStackBundle()
        stack.settings.setMyotisNetworkEnabled(.mainnet, false)
        light = ScriptedLightClient()
        light.isReady = false
        profile = .temporaryDirectory.appending(path: "names-\(UUID().uuidString)")
        let shell = CoreShell(
            settings: stack.settings, myotis: light, prover: ScriptedProver(),
            http: StubHTTP.client { [network] in await network.answer($0, $1) },
            gateway: { [network] url, _, _ in
                network.gateways.withLock { $0.append(url) }
                return (200, Data(#"{"data":"0xcafe"}"#.utf8))
            }
        )
        runtime = CoreRuntime(shell: shell, root: profile)
        resolver = NameResolver(runtime: runtime, settings: stack.settings, chains: stack.chainStore, myotis: light)
    }

    override func tearDown() async throws {
        await (try? runtime.run())?.session.close()
        try? FileManager.default.removeItem(at: profile)
    }

    private func use(_ servers: [String], own: String = "") {
        stack.chainStore.updateRPCURLs(forChainID: Chain.mainnetID, servers)
        stack.settings.ensRpcUrl = own
        stack.settings.ensResolutionEnabled = own.isEmpty ? SettingsStore.defaultResolutionEnabled : [.direct]
    }

    private func trust(line: UInt = #line) async throws -> ENSTrust {
        let found = try await resolver.resolveContent("vitalik.eth")
        XCTAssertEqual(found.uri.absoluteString, "ipfs://vitalik.eth", line: line)
        XCTAssertEqual(found.contentRef, "QmW81r84Aihiqqi2Jw6nM1LnpeMfRCenRxtjwHNkXVkZYa", line: line)
        return found.trust
    }

    // MARK: - Which servers

    func testThreeProvidersCanVouchForAnAnswer() async throws {
        use(["https://a.example", "https://b.example", "https://c.example"])
        let trust = try await trust()
        XCTAssertEqual(trust.level, .verified)
        XCTAssertEqual(trust.method, .quorum)
        XCTAssertEqual(trust.agreed.count, 2)
    }

    /// Three addresses, but two providers.
    func testOneProviderIsNoQuorum() async throws {
        use(["https://eth.alchemy.com/1", "https://base.alchemy.com/2", "https://b.example"])
        let trust = try await trust()
        XCTAssertEqual(trust.level, .unverified)
        XCTAssertEqual(trust.queried.count, 1)
    }

    func testOnlyTheUsersOwnServer() async throws {
        use([], own: "https://own.example/key")
        let trust = try await trust()
        XCTAssertEqual(trust.level, .userConfigured)
        XCTAssertEqual(trust.queried, ["own.example"])
        XCTAssertEqual(network.asked.withLock(\.self), ["own.example"])
    }

    /// It would be asked for names the user meant for their own.
    func testNoServerStandsInForAnOwnOneThatCannotBe() async throws {
        use(["https://a.example"], own: "not a server")
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.failed {}
        XCTAssertEqual(network.asked.withLock(\.self), [])
    }

    func testNoServerAtAll() async throws {
        use([])
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.failed(let message) {
            XCTAssertFalse(message.isEmpty)
        }
    }

    /// The next lookup is for the new servers, though nobody said so.
    func testServersTakenOutAreNotAskedAgain() async throws {
        use(["https://a.example"])
        _ = try await trust()
        network.asked.withLock { $0 = [] }
        use(["https://b.example"])
        let trust = try await trust()
        XCTAssertEqual(trust.queried, ["b.example"])
        XCTAssertEqual(network.asked.withLock(\.self), ["b.example"])
    }

    /// The engine can't be told now, so nobody knows what it knows. Told of
    /// the old servers again, it must ask them.
    func testAChangeThatDidNotArrive() async throws {
        use(["https://a.example"])
        let run = try await runtime.run()
        let naming = naming { [stack] in
            let configured = NameResolver.configuration(settings: stack!.settings, chains: stack!.chainStore, endpoints: $0)
            // More of them than the engine takes.
            return stack!.settings.ensQuorumK == 65 ? (configured.0.with(count: 65), []) : configured
        }
        _ = try await lookup("one.eth", naming)
        let before = stack.settings.ensQuorumK
        stack.settings.ensQuorumK = 65
        do {
            _ = try await lookup("two.eth", naming)
            XCTFail("found")
        } catch let failure as CoreNaming.Failure { XCTAssertFalse(failure.message.isEmpty) }
        stack.settings.ensQuorumK = before
        let after = try await lookup("three.eth", naming)
        XCTAssertEqual(after.type, "ok")
        let same = try await runtime.run()
        XCTAssertTrue(same === run)
    }

    /// Neither may the engine keep what came through a gateway, because it
    /// couldn't be told in between.
    func testGatewaysAreForgottenThoughAChangeDidNotArrive() async throws {
        network.scenario = "ccip-fast-gateway"
        use(["https://a.example"])
        let naming = naming { [stack] in
            let configured = NameResolver.configuration(settings: stack!.settings, chains: stack!.chainStore, endpoints: $0)
            return stack!.settings.ensQuorumK == 65 ? (configured.0.with(count: 65), []) : configured
        }
        let first = try await lookup("vitalik.eth", naming)
        XCTAssertEqual(first.type, "ok")
        let before = stack.settings.ensQuorumK
        stack.settings.ensQuorumK = 65
        _ = try? await lookup("two.eth", naming)
        stack.settings.ensQuorumK = before
        stack.settings.enableCcipRead = false
        network.asked.withLock { $0 = [] }
        let second = try? await lookup("vitalik.eth", naming)
        XCTAssertNotEqual(second?.type, "ok")
        XCTAssertNotEqual(network.asked.withLock(\.self), [])
        XCTAssertEqual(network.gateways.withLock(\.count), 1)
    }

    // MARK: - Where a page is

    /// `ipns://example.com` already means what DNS says about it.
    func testANameFromDNSWithAChangingSiteLoadsByItsKey() async throws {
        use(["https://a.example"])
        // The recorded content hash, as an IPNS key.
        network.edit = { $0.replacing("e30101701220", with: "e50101721220") }
        let key = try await resolver.resolveContent("example.com")
        XCTAssertEqual(key.codec, .ipns)
        XCTAssertEqual(key.uri.absoluteString, "ipns://\(key.contentRef)")
        XCTAssertEqual(key.name, "example.com")
        XCTAssertEqual(IpfsSchemeHandler.gatewayStylePath(for: key.uri), "/ipns/\(key.contentRef)/")
        let name = try await resolver.resolveContent("vitalik.eth")
        XCTAssertEqual(name.uri.absoluteString, "ipns://vitalik.eth")
        XCTAssertEqual(name.contentRef, key.contentRef)
    }

    func testATezosNameKeepsItsPath() async throws {
        network.scenario = "tezos-agree"
        network.edit = { $0.replacing(/"bytes":"2269706673[0-9a-f]*"/, with: "\"bytes\":\"\(Data(#""ipns://docs.example/site""#.utf8).hexString)\"") }
        let site = try await resolver.resolveContent("Alice.tez")
        XCTAssertEqual(site.codec, .ipns)
        XCTAssertEqual(site.uri.absoluteString, "ipns://alice.tez/")
        XCTAssertEqual(site.contentRef, "docs.example")
        XCTAssertEqual(site.basePath, "/site")
        XCTAssertEqual(site.trust.system, .tezos)
        XCTAssertEqual(site.trust.level, .verified)
        XCTAssertEqual([site.trust.k, site.trust.m, site.trust.agreed.count], [3, 3, 3])
        XCTAssertEqual(
            IpfsSchemeHandler.gatewayStylePath(for: site.uri, resolvedTo: site.contentRef, basePath: site.basePath),
            "/ipns/docs.example/site/"
        )
    }

    /// ENS has records for as many networks as 31 bits count.
    func testTheLastNetwork() async throws {
        use(["https://a.example"])
        for (chain, isKnown) in [(0, false), (Int(Int32.max), true), (Int(Int32.max) + 1, false)] {
            for lookup in [
                { _ = try await self.resolver.resolveAddress("vitalik.eth", chainID: chain) },
                { _ = try await self.resolver.reverseResolve(address: .init("0x" + String(repeating: "11", count: 20)), chainID: chain) },
            ] {
                network.asked.withLock { $0 = [] }
                do { try await lookup() } catch ENSResolutionError.unsupportedChain { XCTAssertFalse(isKnown) } catch {}
                XCTAssertEqual(!network.asked.withLock(\.isEmpty), isKnown, "\(chain)")
            }
        }
    }

    /// The way it was typed isn't always the way it is written.
    func testANameIsReturnedAsItIsWritten() async throws {
        network.scenario = "ccip-fast-gateway"
        use(["https://a.example"])
        let typed = try XCTUnwrap(BrowserURL.parse("\u{FF36}italik.eth/")?.name)
        XCTAssertNotEqual(typed, "vitalik.eth")
        let content = try await resolver.resolveContent(typed)
        XCTAssertEqual([content.name, content.uri.nameHost], ["vitalik.eth", "vitalik.eth"])
    }

    // MARK: - Gateways

    func testANameThatNeedsAGateway() async throws {
        network.scenario = "ccip-fast-gateway"
        use(["https://a.example"])
        _ = try await trust()
        XCTAssertEqual(network.gateways.withLock(\.count), 1)

        // An answer that came through one isn't used any more either.
        stack.settings.enableCcipRead = false
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.notFound(.ccipDisabled) {}
        XCTAssertEqual(network.gateways.withLock(\.count), 1)

        // From one server alone, the engine doesn't say what was missing.
        use([], own: "https://own.example")
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.failed(let message) { XCTAssertTrue(message.contains("CCIP-Read"), message) }
        XCTAssertEqual(network.gateways.withLock(\.count), 1)
        use(["https://a.example"])

        // Another failure keeps its own reason.
        network.scenario = "none"
        resolver.invalidate()
        for name in ["vitalik.eth", "ab--cd.eth", "alice.tez"] {
            do {
                _ = try await resolver.resolveContent(name)
                XCTFail("found")
            } catch {
                let shown = ENSErrorFormatting.describe(error)
                XCTAssertFalse(shown.contains("CCIP-Read"), shown)
            }
        }

        stack.settings.enableCcipRead = true
        network.scenario = "ccip-fast-gateway"
        _ = try await trust()
        XCTAssertEqual(network.gateways.withLock(\.count), 2)
    }

    // MARK: - Time

    func testALookupEndsWithItsTime() async throws {
        network.isSilent = true
        stack.settings.ensQuorumTimeoutMs = 1000
        use(["https://a.example"])
        let naming = naming(deadline: .milliseconds(300)) { [stack] in
            NameResolver.configuration(settings: stack!.settings, chains: stack!.chainStore, endpoints: $0)
        }
        let start = ContinuousClock.now
        do {
            _ = try await lookup("vitalik.eth", naming)
            XCTFail("found")
        } catch let failure as CoreNaming.Failure { XCTAssertFalse(failure.message.isEmpty) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        await fulfillment(of: [network.ended], timeout: 5)
    }

    /// Settings that never come to rest would have it telling the engine
    /// for ever.
    func testItEndsWhileTheSettingsKeepChanging() async throws {
        use(["https://a.example"])
        var changes = 0
        let naming = naming(deadline: .milliseconds(500)) { [stack] in
            changes += 1
            stack!.settings.ensQuorumTimeoutMs = 1000 + changes
            return NameResolver.configuration(settings: stack!.settings, chains: stack!.chainStore, endpoints: $0)
        }
        let start = ContinuousClock.now
        do {
            _ = try await lookup("vitalik.eth", naming)
            XCTFail("found")
        } catch let failure as CoreNaming.Failure { XCTAssertEqual(failure.message, CoreNaming.Failure.tookTooLong.message) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        XCTAssertGreaterThan(changes, 1)

        let given = Task { try await self.lookup("vitalik.eth", self.naming(configure: naming.configure)) }
        try await Task.sleep(for: .milliseconds(50))
        given.cancel()
        do {
            _ = try await given.value
            XCTFail("found")
        } catch is CancellationError {}
    }

    private func naming(
        deadline: Duration = .seconds(20), configure: @escaping CoreNaming.Configure
    ) -> CoreNaming {
        CoreNaming(
            runtime: runtime, configure: configure, availability: { .init(ready: false, enabled: false) }, deadline: deadline
        )
    }

    private func lookup(_ name: String, _ naming: CoreNaming) async throws -> Wire.Content {
        nonisolated struct Name: Encodable { let name: String }
        let answer: CoreNaming.Answer<Wire.Content> = try await naming.lookup(
            "naming.resolve_content", Name(name: name), in: .ens
        )
        return answer.result
    }

    func testAnEngineThatCannotStart() async throws {
        let runtime = CoreRuntime { _, _ in throw CoreEnd.storage }
        let resolver = NameResolver(
            runtime: runtime, settings: stack.settings, chains: stack.chainStore, myotis: light
        )
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.engineEnded(let end) {
            XCTAssertEqual(end, .storage)
        }
    }
}

private extension NamingConfiguration {
    func with(count: Int) -> Self {
        Self(
            rpc: (0..<count).map { .init(endpoint: "e\($0)", provider: $0) }, direct: direct, policy: policy, quorum: quorum,
            myotis_enabled: myotis_enabled, tezos: tezos, asksGateways: asksGateways
        )
    }
}

/// Servers that all say what one did in a recorded lookup.
nonisolated private final class Network: @unchecked Sendable {
    private static let recording = try! Recording.named("naming-replay")
    var scenario = "quorum-agree"
    var isSilent = false
    /// What is different in the answers.
    var edit: (String) -> String = { $0 }
    let asked = Mutex<Set<String>>([])
    let gateways = Mutex<[String]>([])
    let ended = {
        let ended = XCTestExpectation(description: "the server is no longer asked")
        ended.assertForOverFulfill = false
        return ended
    }()

    func answer(_ request: URLRequest, _ body: Data) async -> StubHTTP.Answer? {
        asked.withLock { _ = $0.insert(request.url!.host()!) }
        if isSilent {
            try? await Task.sleep(for: .seconds(30))
            if Task.isCancelled { ended.fulfill() }
            return nil
        }
        guard let scenario = Self.recording.scenarios.first(where: { $0.id == scenario }) else { return nil }
        if scenario.system == "tezos" {
            let path = request.url!.path()
            let first = scenario.io.first { exchange in exchange.path.map(path.hasSuffix) == true }
            return first?.answer?["body"]?.string.map { .init(200, edit($0)) }
        }
        guard let ask = JSONValue(text: String(decoding: body, as: UTF8.self)) else { return nil }
        let call = ask["params"]?.array?.first?["data"]
        let alike = scenario.io.filter { $0.method == ask["method"]?.string }
        // Another name than was recorded gets the same answer.
        let first = alike.first { $0.method != "eth_call" || $0.params?.array?.first?["data"] == call } ?? alike.first
        return first?.answer?["body"]?.string.map { body in
            .init(200, edit(body.replacing(/"id":\d+/, with: "\"id\":\(Int(ask["id"]?.number ?? 0))")))
        }
    }
}
