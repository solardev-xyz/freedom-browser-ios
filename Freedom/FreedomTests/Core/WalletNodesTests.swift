import CoreKit
@testable import Freedom
import RadicleKit
import SwarmKit
import XCTest

/// Whose identity the two nodes have, by what the engine says of it. The
/// nodes and the engine are scripted.
@MainActor
final class WalletNodesTests: XCTestCase {
    private static let wallet = TestPhrase.node, own = "0x1111111111111111111111111111111111111111"

    /// What the engine says, and what it was asked for.
    private final class Engine {
        var swarm = #"{"from":"own"}"#, radicle = #"{"from":"own"}"#
        var fails = false
        var asked: [String] = []
        let link = ScriptedEngine()
        private var answering: Task<Void, Never>?

        nonisolated deinit {}

        func open(_ events: AsyncStream<CoreEvent>.Continuation) async throws -> CoreSession {
            let session = try await link.session(events: events)
            answering = Task { [weak self, link] in
                while !Task.isCancelled {
                    guard !link.unread.isEmpty else { try? await Task.sleep(for: .milliseconds(2)); continue }
                    guard let text = try? await link.next(), let ask = JSONValue(text: text), let self,
                          case .number(let id)? = ask["id"], let method = ask["method"]?.string else { return }
                    asked.append(method)
                    link.answer(UInt64(id), answer(to: method))
                }
            }
            return session
        }

        func stop() { answering?.cancel() }

        private func answer(to method: String) -> String {
            if fails { return #""error":{"code":"storage","message":"it can't be read"}"# }
            if method == "nodes.use_wallet" { radicle = #"{"from":"wallet","did":"did:key:wallet"}"# }
            return method == "nodes.identities" ? #""result":{"swarm":\#(swarm),"radicle":\#(radicle)}"# : #""result":{}"#
        }
    }

    private final class Swarm: SwarmProcess {
        var status = SwarmStatus.idle
        var walletAddress = ""
        /// Whose it is that the engine starts it with.
        var wallets: String?
        var refusal: CoreNodeStart?
        /// With its own identity or not, and "stop".
        var log: [String] = []

        nonisolated deinit {}

        func start(_: SwarmConfig, session _: CoreSession, own: Bool) async -> CoreNodeStart {
            log.append(own ? "own" : "wallet")
            if let refusal { return refusal }
            let isOwn = own || wallets == nil
            (status, walletAddress) = (.running, isOwn ? WalletNodesTests.own : wallets!)
            return isOwn ? .own : .wallet
        }

        func stop() async {
            if status == .running { log.append("stop") }
            (status, walletAddress) = (.stopped, "")
        }
    }

    private final class Radicle: RadicleProcess {
        var status = RadicleStatus.idle
        var did: String?
        var next = "did:key:own"
        var log: [String] = []

        nonisolated deinit {}

        func start(session _: CoreSession) async -> CoreNodeStart {
            log.append("start")
            (status, did) = (.running, next)
            return next == "did:key:own" ? .own : .wallet
        }

        func shutdown() async {
            if status == .running { log.append("stop") }
            (status, did) = (.stopped, nil)
        }
    }

    private let engine = Engine(), swarm = Swarm(), radicle = Radicle()
    private var defaults: UserDefaults!
    private var settings: SettingsStore!
    private var folder: URL!
    private var nodes: WalletNodes!
    private var runtime: CoreRuntime!
    /// What the Swarm node says it has; nil, that it can't tell.
    private let holdings = Shared<WalletNodes.Holdings?>(nil)
    private let looks = Shared(0)

    override func setUp() async throws {
        folder = .temporaryDirectory.appending(path: "nodes-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: folder.lastPathComponent)
        settings = SettingsStore(defaults: defaults)
        (settings.swarmNodeEnabled, settings.radicleNodeEnabled) = (true, true)
        runtime = CoreRuntime { [engine] _, events in try await engine.open(events) }
        make()
    }

    override func tearDown() async throws {
        engine.stop()
        await (try? runtime.run())?.session.close()
        (nodes, runtime, settings) = (nil, nil, nil)
        defaults.removePersistentDomain(forName: folder.lastPathComponent)
        try FileManager.default.removeItem(at: folder)
    }

    /// As at the app's start.
    private func make() {
        nodes = WalletNodes(
            runtime: runtime, swarm: swarm, radicle: radicle, settings: settings,
            config: SwarmConfig(dataDir: folder, rpcEndpoint: nil), defaults: defaults, patience: .milliseconds(5),
            look: { [holdings, looks] in
                looks.now += 1
                return holdings.now
            }
        )
    }

    private func hasWallet() {
        engine.swarm = #"{"from":"wallet","address":"\#(Self.wallet)"}"#
        engine.radicle = #"{"from":"wallet","did":"did:key:wallet"}"#
        // Ant says its address in its own way.
        (swarm.wallets, radicle.next) = (Self.wallet.lowercased(), "did:key:wallet")
    }

    private func hasNoWallet() {
        (engine.swarm, engine.radicle) = (#"{"from":"own"}"#, #"{"from":"own"}"#)
        (swarm.wallets, radicle.next) = (nil, "did:key:own")
    }

    /// Ant's folder has an identity that isn't the wallet's.
    private func hasOwnSwarm() throws {
        try Data("{}".utf8).write(to: folder.appending(path: "identity.json"))
    }

    private func until(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what, line: line)
    }

    // MARK: - The wallet

    func testTheyStartAsTheWallets() async {
        hasWallet()
        await nodes.settled()
        await nodes.settled()
        XCTAssertEqual(swarm.log, ["wallet"], "once")
        XCTAssertEqual(radicle.log, ["start"])
        XCTAssertEqual(nodes.swarmAddress, Self.wallet.lowercased())
        XCTAssertTrue(nodes.isRadicleTheWallets)
        XCTAssertEqual(nodes.swarmPhase, .ready)
        XCTAssertEqual(looks.now, 0)
    }

    /// Without a wallet each has its own, whose address nobody is shown: it
    /// is another once there is a wallet.
    func testAWalletComesAndGoes() async throws {
        await nodes.settled()
        XCTAssertEqual(swarm.walletAddress, Self.own)
        XCTAssertNil(nodes.swarmAddress)
        XCTAssertFalse(nodes.isRadicleTheWallets)

        hasWallet()
        engine.link.message(#"{"type":"event","event":"vault.unlocked","data":{"epoch":1}}"#)
        try await until("it is the wallet's") { nodes.swarmAddress != nil && nodes.isRadicleTheWallets }
        XCTAssertEqual(swarm.log, ["wallet", "stop", "wallet"])

        let deleted: Bool = try await nodes.whileStopped {
            XCTAssertEqual([swarm.status == .stopped, radicle.status == .stopped], [true, true])
            await nodes.settled()
            XCTAssertEqual(swarm.status, .stopped, "nor does it start meanwhile")
            hasNoWallet()
            return true
        }
        XCTAssertTrue(deleted)
        try await until("both run again") { swarm.status == .running && radicle.status == .running }
        XCTAssertEqual(swarm.walletAddress, Self.own)
        XCTAssertNil(nodes.swarmAddress)
    }

    /// The update of the app has taken the wallet over, and it hasn't been
    /// opened since.
    func testAWalletThatHasToBeOpenedFirst() async throws {
        (engine.swarm, engine.radicle) = (#"{"from":"after_unlock"}"#, #"{"from":"after_unlock"}"#)
        await nodes.settled()
        XCTAssertEqual([nodes.swarmWait, nodes.radicleWait], [.unlock, .unlock])
        XCTAssertEqual(swarm.log + radicle.log, [])
        hasWallet()
        engine.link.message(#"{"type":"event","event":"vault.unlocked","data":{"epoch":1}}"#)
        try await until("they start") { nodes.swarmAddress != nil && nodes.isRadicleTheWallets }
        XCTAssertEqual([nodes.swarmWait, nodes.radicleWait], [nil, nil])
    }

    /// The Keychain is closed, or the engine can't say: nothing starts as
    /// somebody else, and it is tried again.
    func testLater() async throws {
        hasWallet()
        engine.fails = true
        await nodes.settled()
        XCTAssertEqual([nodes.swarmWait, nodes.radicleWait], [.later, .later])
        XCTAssertEqual(swarm.log + radicle.log, [])
        engine.fails = false
        swarm.refusal = .unavailable
        try await until("the phone is locked") { swarm.log.contains("wallet") && radicle.status == .running }
        XCTAssertEqual(nodes.swarmWait, .later)
        swarm.refusal = nil
        try await until("it runs") { nodes.swarmAddress != nil }
        XCTAssertNil(nodes.swarmWait)
    }

    /// It can't say for a moment, just when the wallet comes.
    func testLaterWhileTheyRun() async throws {
        await nodes.settled()
        hasWallet()
        engine.fails = true
        await nodes.settled()
        XCTAssertEqual([nodes.swarmWait, nodes.radicleWait], [nil, nil], "they run")
        XCTAssertEqual(swarm.walletAddress, Self.own)
        engine.fails = false
        try await until("they are the wallet's") { nodes.swarmAddress != nil && nodes.isRadicleTheWallets }
    }

    func testTheSwitches() async {
        hasWallet()
        settings.radicleNodeEnabled = false
        await nodes.settled()
        XCTAssertEqual(radicle.log, [])
        settings.radicleNodeEnabled = true
        settings.swarmNodeEnabled = false
        await nodes.settled()
        XCTAssertEqual(radicle.log, ["start"])
        XCTAssertEqual(swarm.status, .stopped)
        XCTAssertNil(nodes.swarmAddress)
        XCTAssertEqual(nodes.swarmPhase, .off)
    }

    // MARK: - What Ant has of its own

    func testTheUserIsAskedBeforeWhatItHasIsOutOfReach() async throws {
        try hasOwnSwarm()
        hasWallet()
        let some = WalletNodes.Holdings(xdai: 5, xbzz: 0, hasChequebook: true, batches: 2)
        await nodes.settled()
        XCTAssertEqual(swarm.log, ["own"])
        try await until("it is asked more than once") { looks.now > 2 }
        XCTAssertNil(nodes.ownSwarm, "it can't tell yet")
        holdings.now = some
        try await until("the user is asked") { nodes.ownSwarm != nil }
        XCTAssertEqual(nodes.ownSwarm?.holdings, some)
        XCTAssertEqual(nodes.ownSwarm?.address, Self.own)
        XCTAssertNil(nodes.swarmAddress)
        await nodes.settled()
        XCTAssertEqual(swarm.log, ["own"], "it goes on")

        nodes.useWalletForSwarm()
        await nodes.settled()
        XCTAssertEqual(swarm.log, ["own", "stop", "wallet"])
        XCTAssertNil(nodes.ownSwarm)
        XCTAssertNotNil(nodes.swarmAddress)

        // Nobody is asked twice about the same wallet.
        await swarm.stop()
        swarm.log = []
        make()
        await nodes.settled()
        XCTAssertEqual(swarm.log, ["wallet"])

        // Another one is another question.
        engine.swarm = #"{"from":"wallet","address":"0x2222222222222222222222222222222222222222"}"#
        swarm.wallets = "2222222222222222222222222222222222222222"
        await nodes.settled()
        XCTAssertEqual(swarm.log, ["wallet", "stop", "own"])
        try await until("the user is asked") { nodes.ownSwarm != nil }
    }

    func testOneThatHasNothingIsNoQuestion() async throws {
        try hasOwnSwarm()
        hasWallet()
        holdings.now = WalletNodes.Holdings()
        await nodes.settled()
        try await until("it is the wallet's") { nodes.swarmAddress != nil }
        XCTAssertEqual(swarm.log, ["own", "stop", "wallet"])
        XCTAssertNil(nodes.ownSwarm)
    }

    /// The same wallet comes back, and the node got something in between.
    func testWhatItGetsWithoutAWalletIsAskedAbout() async throws {
        try hasOwnSwarm()
        hasWallet()
        holdings.now = WalletNodes.Holdings()
        await nodes.settled()
        try await until("it is the wallet's") { nodes.swarmAddress != nil }
        hasNoWallet()
        await nodes.settled()
        XCTAssertEqual(swarm.walletAddress, Self.own)
        holdings.now = WalletNodes.Holdings(xdai: 5, xbzz: 0, hasChequebook: false, batches: 1)
        hasWallet()
        await nodes.settled()
        try await until("the user is asked") { nodes.ownSwarm != nil }
        XCTAssertEqual(swarm.walletAddress, Self.own)
    }

    /// The node was off all the while.
    func testWhatItGetsWhileItIsOffIsAskedAbout() async throws {
        try hasOwnSwarm()
        settings.radicleNodeEnabled = false
        // The engine's word that it is gone may be lost, and so may the next.
        for (isGone, isHeard) in [(false, true), (true, false), (true, true)] {
            hasWallet()
            settings.swarmNodeEnabled = true
            holdings.now = WalletNodes.Holdings()
            await nodes.settled()
            try await until("it is the wallet's") { nodes.swarmAddress != nil }
            settings.swarmNodeEnabled = false
            await nodes.settled()
            struct Failed: Error {}
            do {
                try await nodes.whileStopped {
                    if isGone { hasNoWallet() }
                    engine.fails = isGone && isHeard
                    if !isGone || !isHeard { throw Failed() }
                }
            } catch is Failed {}
            await nodes.settled()
            holdings.now = WalletNodes.Holdings(xdai: 5, xbzz: 0, hasChequebook: false, batches: 1)
            hasWallet()
            engine.fails = false
            settings.swarmNodeEnabled = true
            await nodes.settled()
            if isGone {
                try await until("the user is asked") { nodes.ownSwarm != nil }
                XCTAssertEqual(swarm.walletAddress, Self.own)
                hasNoWallet()
                await nodes.settled()
            } else {
                XCTAssertNotNil(nodes.swarmAddress, "the wallet never went, and the user had agreed")
            }
        }
    }

    func testNobodyIsAskedAboutAWalletThatIsGone() async throws {
        try hasOwnSwarm()
        hasWallet()
        await nodes.settled()
        try await until("the user is asked") { nodes.ownSwarm != nil }
        hasNoWallet()
        await nodes.settled()
        XCTAssertNil(nodes.ownSwarm)
        holdings.now = WalletNodes.Holdings(xdai: 0, xbzz: 7, hasChequebook: false, batches: 0)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(nodes.ownSwarm)
        XCTAssertEqual(swarm.log, ["own"], "it was its own all along")
    }

    /// It never says what it has, as without a way to the chain.
    func testOneThatCannotTell() async throws {
        try hasOwnSwarm()
        hasWallet()
        await nodes.settled()
        try await until("the user is asked") { nodes.ownSwarm != nil }
        XCTAssertNil(nodes.ownSwarm?.holdings)
        XCTAssertGreaterThanOrEqual(looks.now, 20)
        holdings.now = WalletNodes.Holdings(xdai: 0, xbzz: 7, hasChequebook: false, batches: 0)
        try await until("it can now") { nodes.ownSwarm?.holdings?.xbzz == 7 }
        XCTAssertEqual(swarm.log, ["own"])
    }

    // MARK: - An old Radicle identity

    func testAnOldRadicleIdentityStaysUntilTheUserSaysOtherwise() async throws {
        hasWallet()
        engine.radicle = #"{"from":"old_app","did":"did:key:old","wallet":"did:key:wallet"}"#
        radicle.next = "did:key:old"
        await nodes.settled()
        XCTAssertEqual(nodes.oldRadicle, .init(did: "did:key:old", wallet: "did:key:wallet"))
        XCTAssertFalse(nodes.isRadicleTheWallets)
        radicle.next = "did:key:wallet"
        try await nodes.useWalletForRadicle()
        XCTAssertTrue(engine.asked.contains("nodes.use_wallet"))
        XCTAssertEqual(radicle.log, ["start", "stop", "start"])
        XCTAssertNil(nodes.oldRadicle)
        XCTAssertTrue(nodes.isRadicleTheWallets)
        XCTAssertEqual(swarm.log, ["wallet"], "the other goes on")
    }
}
