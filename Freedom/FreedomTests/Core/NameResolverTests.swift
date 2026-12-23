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
            settings: stack.settings, myotis: light, http: StubHTTP.client { [network] in await network.answer($0, $1) },
            gateway: { [network] url, _, _ in
                network.gateways.withLock { $0.append(url) }
                return (200, Data(#"{"data":"0xcafe"}"#.utf8))
            }
        )
        runtime = CoreRuntime(shell: shell, root: profile)
        resolver = NameResolver(
            runtime: runtime, shell: shell, settings: stack.settings, chains: stack.chainStore, myotis: light
        )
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
        use(["https://b.example"])
        let trust = try await trust()
        XCTAssertEqual(trust.queried, ["b.example"])
    }

    // MARK: - Gateways

    func testANameThatNeedsAGateway() async throws {
        network.scenario = "ccip-fast-gateway"
        use(["https://a.example"])
        _ = try await trust()
        XCTAssertEqual(network.gateways.withLock(\.count), 1)

        stack.settings.enableCcipRead = false
        resolver.invalidate()
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.notFound(.ccipDisabled) {}
        XCTAssertEqual(network.gateways.withLock(\.count), 1)
    }

    // MARK: - Time

    func testALookupEndsWithItsTime() async throws {
        network.isSilent = true
        stack.settings.ensQuorumTimeoutMs = 1000
        use(["https://a.example"])
        let naming = CoreNaming(
            runtime: runtime,
            configure: { [stack] in
                NameResolver.configuration(settings: stack!.settings, chains: stack!.chainStore, endpoints: $0)
            },
            availability: { .init(ready: false, enabled: false) }, deadline: .milliseconds(300)
        )
        nonisolated struct Name: Encodable { let name: String }
        let start = ContinuousClock.now
        do {
            let _: CoreNaming.Answer<Wire.Content> = try await naming.lookup(
                "naming.resolve_content", Name(name: "vitalik.eth"), in: .ens
            )
            XCTFail("found")
        } catch let failure as CoreNaming.Failure {
            XCTAssertFalse(failure.message.isEmpty)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        await fulfillment(of: [network.ended], timeout: 5)
    }

    func testAnEngineThatCannotStart() async throws {
        let runtime = CoreRuntime { _ in throw CoreEnd.storage }
        let shell = CoreShell(settings: stack.settings, myotis: light)
        let resolver = NameResolver(
            runtime: runtime, shell: shell, settings: stack.settings, chains: stack.chainStore, myotis: light
        )
        do {
            _ = try await resolver.resolveContent("vitalik.eth")
            XCTFail("found")
        } catch ENSResolutionError.engineEnded(let end) {
            XCTAssertEqual(end, .storage)
        }
    }
}

/// Servers that all say what one did in a recorded lookup.
nonisolated private final class Network: @unchecked Sendable {
    private static let recording = try! Recording.named("naming-replay")
    var scenario = "quorum-agree"
    var isSilent = false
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
        guard let ask = JSONValue(text: String(decoding: body, as: UTF8.self)),
              let scenario = Self.recording.scenarios.first(where: { $0.id == scenario })
        else { return nil }
        let call = ask["params"]?.array?.first?["data"]
        let first = scenario.io.first { exchange in
            exchange.method == ask["method"]?.string
                && (exchange.method != "eth_call" || exchange.params?.array?.first?["data"] == call)
        }
        return first?.answer?["body"]?.string.map { body in
            .init(200, body.replacing(/"id":\d+/, with: "\"id\":\(Int(ask["id"]?.number ?? 0))"))
        }
    }
}
