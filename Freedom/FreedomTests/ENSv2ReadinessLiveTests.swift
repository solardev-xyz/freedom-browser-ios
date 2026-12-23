import CoreKit
import MyotisKit
import XCTest
import web3
@testable import Freedom

/// Live mainnet run of the ENSv2 readiness guide's fixtures
/// (https://docs.ens.domains/web/ensv2-readiness/) through the app and
/// freedom-core's engine: one server, and a quorum. Disabled by default.
///
///   TEST_RUNNER_ENSV2_LIVE=1 xcodebuild test \
///     -project Freedom/Freedom.xcodeproj -scheme Freedom \
///     -destination 'id=<sim-udid>' \
///     -only-testing FreedomTests/ENSv2ReadinessLiveTests
@MainActor
final class ENSv2ReadinessLiveTests: XCTestCase {
    private var stack: ChainStackBundle!
    private var profile: URL!
    private var runtime: CoreRuntime!

    private struct Fixture {
        let name: String
        let chainID: Int
        let address: String
    }

    /// The guide's fixtures plus the chain-specific pair desktop's audit
    /// verified. Ethereum rows use the legacy record, the Base row the
    /// ENSIP-11 multicoin record.
    private static let fixtures: [Fixture] = [
        Fixture(name: "ur.integration-tests.eth", chainID: 1, address: "0x2222222222222222222222222222222222222222"),
        Fixture(name: "test.offchaindemo.eth", chainID: 1, address: "0x779981590E7Ccc0CFAe8040Ce7151324747cDb97"),
        Fixture(name: "gregskril.com", chainID: 1, address: "0x179A862703a4adfb29896552DF9e307980D19285"),
        Fixture(name: "test.ses.eth", chainID: 1, address: "0x2B0F09F23193de2Fb66258a10886B9f06903276c"),
        Fixture(name: "test.ses.eth", chainID: 8453, address: "0x7d3a48269416507E6d207a9449E7800971823Ffa"),
    ]

    override func setUp() async throws {
        try await super.setUp()
        guard ProcessInfo.processInfo.environment["ENSV2_LIVE"] == "1" else {
            throw XCTSkip("Set TEST_RUNNER_ENSV2_LIVE=1 to run the live ENSv2 readiness suite")
        }
        executionTimeAllowance = 180
        stack = try ChainStackBundle()
        stack.settings.enableCcipRead = true
        profile = .temporaryDirectory.appending(path: "ensv2-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        await (try? runtime?.run())?.session.close()
        if let profile { try? FileManager.default.removeItem(at: profile) }
        try await super.tearDown()
    }

    private func resolver(_ method: NameMethod) -> NameResolver {
        stack.settings.setResolutionOrder([method])
        stack.settings.ensResolutionEnabled = [method]
        let light = MyotisNode()
        let shell = CoreShell(
            settings: stack.settings, myotis: light, prover: ColibriProver(chains: stack.chainStore)
        )
        runtime = CoreRuntime(shell: shell, root: profile)
        return NameResolver(
            runtime: runtime, settings: stack.settings, chains: stack.chainStore, myotis: light
        )
    }

    private func check(_ resolver: NameResolver, label: String) async {
        for fixture in Self.fixtures {
            do {
                let address = try await resolver.resolveAddress(fixture.name, chainID: fixture.chainID).address
                XCTAssertEqual(
                    address.asString().lowercased(), fixture.address.lowercased(),
                    "\(label): \(fixture.name) on chain \(fixture.chainID)"
                )
                print("[ensv2] \(label) \(fixture.name)@\(fixture.chainID) → \(address.toChecksumAddress())")
            } catch {
                XCTFail("\(label): \(fixture.name) on chain \(fixture.chainID) failed: \(ENSErrorFormatting.describe(error)) [\(error)]")
            }
        }
    }

    func testDirectSingleSource() async {
        await check(resolver(.direct), label: "direct")
    }

    func testBlockPinnedQuorum() async {
        await check(resolver(.quorum), label: "quorum")
    }

    /// The checker fixture's contenthash is the plain-text IPFS file the
    /// plain-text probe exists for.
    func testCheckerContenthashResolvesToTheIpfsFixture() async throws {
        let content = try await resolver(.quorum).resolveContent("ur.integration-tests.eth")
        XCTAssertEqual(content.codec, .ipfs)
        XCTAssertEqual(content.contentRef, "Qmaisz6NMhDB51cCvNWa1GMS7LU1pAxdF4Ld6Ft9kZEP2a")
        XCTAssertEqual(content.uri.absoluteString, "ipfs://ur.integration-tests.eth")
        print("[ensv2] contenthash ur.integration-tests.eth → \(content.uri) via \(content.trust.method) (\(content.trust.level))")
    }

    /// The reverse record of the Base fixture asks for the Base primary
    /// name (ENSIP-19); it may legitimately be unset, but the call must
    /// not fail and must never return an Ethereum primary for it.
    func testReverseOnBaseUsesTheChainCoinType() async throws {
        let resolver = resolver(.quorum)
        let onBase = try await resolver.reverseResolve(
            address: EthereumAddress("0x7d3a48269416507E6d207a9449E7800971823Ffa"), chainID: 8453
        )
        print("[ensv2] reverse 0x7d3a…3Ffa@8453 → \(onBase)")
        if case .claimed = onBase { XCTFail("Base reverse must not surface a mismatch: \(onBase)") }
    }
}
