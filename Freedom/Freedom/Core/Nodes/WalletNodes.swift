import BigInt
import CoreKit
import Foundation
import OSLog
import RadicleKit
import SwarmKit
import UIKit

private let log = Logger(subsystem: "com.browser.Freedom", category: "Nodes")

/// The Swarm node, as far as it matters whose identity it has.
@MainActor
protocol SwarmProcess: AnyObject {
    var status: SwarmStatus { get }
    /// "" while it doesn't run.
    var walletAddress: String { get }
    func start(_ config: SwarmConfig, session: CoreSession, own: Bool) async -> CoreNodeStart
    func stop() async
}

extension SwarmNode: SwarmProcess {}

/// The Radicle node, likewise.
@MainActor
protocol RadicleProcess: AnyObject {
    var status: RadicleStatus { get }
    var did: String? { get }
    /// Starts it, and lets it find its peers.
    func start(session: CoreSession) async -> CoreNodeStart
    func shutdown() async
}

extension RadicleNode: RadicleProcess {
    var did: String? { identity?.did }

    func start(session: CoreSession) async -> CoreNodeStart {
        let start = await start(alias: "freedom-ios", session: session)
        if start.runs { Task { await connectSeeds() } }
        return start
    }
}

/// The two nodes that have an identity of the wallet's (freedom-core's
/// design 0020). They start with the app, before anyone has opened the
/// wallet. Whoever wants one started or stopped says so here, and each has
/// the identity it should have: the wallet's, or its own where there is none.
@MainActor
@Observable
final class WalletNodes: CoreListener {
    /// Why a node that is switched on doesn't run.
    enum Wait: Equatable {
        /// The wallet has to be opened once.
        case unlock
        /// The phone is locked, or the engine can't say.
        case later
    }

    /// What a Swarm node has under its own identity.
    struct Holdings: Equatable {
        var xdai: BigUInt = 0
        var xbzz: BigUInt = 0
        var hasChequebook = false
        var batches = 0

        var isNothing: Bool { self == Holdings() }
    }

    /// The Swarm node has something of its own that the user can't reach once
    /// it runs as the wallet. So it goes on as it is until they agree.
    struct OwnSwarm: Equatable {
        let address: String
        /// Nil: the node couldn't tell.
        let holdings: Holdings?
        /// The wallet's node.
        fileprivate let wallet: String
    }

    /// Radicle's identity is of another wallet, which the app before the
    /// engine left.
    struct OldRadicle: Equatable {
        let did: String
        /// The wallet's own.
        let wallet: String
    }

    private(set) var swarmWait: Wait?
    private(set) var radicleWait: Wait?
    private(set) var ownSwarm: OwnSwarm?
    private(set) var oldRadicle: OldRadicle?
    /// The Swarm node is being started with another identity.
    private(set) var isSwarmSwitching = false
    /// The wallet's node, while it runs: what the user can pay to. The
    /// address of any other goes with its node.
    private(set) var swarmAddress: String?

    /// The Radicle node runs as the wallet's.
    private(set) var isRadicleTheWallets = false

    @ObservationIgnored private let runtime: CoreRuntime
    @ObservationIgnored private let swarm: any SwarmProcess
    @ObservationIgnored private let radicle: any RadicleProcess
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let config: SwarmConfig
    @ObservationIgnored private let look: () async -> Holdings?
    @ObservationIgnored private let patience: Duration

    /// `look` asks the running Swarm node what it has. Nil: it can't tell
    /// yet, and is asked again after `patience`.
    init(
        runtime: CoreRuntime, swarm: any SwarmProcess, radicle: any RadicleProcess, settings: SettingsStore,
        config: SwarmConfig, defaults: UserDefaults = .standard, patience: Duration = .seconds(3),
        look: @escaping () async -> Holdings?
    ) {
        (self.runtime, self.swarm, self.radicle, self.settings) = (runtime, swarm, radicle, settings)
        (self.config, self.defaults, self.patience, self.look) = (config, defaults, patience, look)
        runtime.add(self)
        NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.settle() } }
    }

    nonisolated deinit {}

    var swarmPhase: SwarmNodePhase {
        .of(status: swarm.status, identitySwapping: isSwarmSwitching, enabled: settings.swarmNodeEnabled)
    }

    // MARK: - When

    func began(_: CoreRuntime.Run) { settle() }
    /// A node goes on without the engine.
    func ended(_: CoreEnd) {}

    func heard(_ event: CoreEvent) {
        if event.name == "vault.unlocked" { settle() }
    }

    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var isStale = false
    @ObservationIgnored private var isHeld = false

    /// Sees to it that both are as they should be. Whatever changes that
    /// calls it: the switches, the wallet, the phone.
    func settle() {
        isStale = true
        guard work == nil else { return }
        work = Task {
            while isStale {
                isStale = false
                await settleOnce()
            }
            work = nil
        }
    }

    func settled() async {
        settle()
        await work?.value
    }

    /// For what takes the wallet off the phone: neither node may run as one
    /// that is gone.
    func whileStopped<Result>(_ body: () async throws -> Result) async throws -> Result {
        isHeld = true
        await settled()
        defer {
            isHeld = false
            settle()
        }
        let result = try await body()
        forgetAgreements()
        return result
    }

    // MARK: - What the user decides

    /// The Swarm node is to be the wallet's. What it has of its own is there
    /// again without the wallet.
    func useWalletForSwarm() {
        guard let ownSwarm else { return }
        agree(to: ownSwarm.wallet)
    }

    func useWalletForRadicle() async throws {
        let _: CoreSession.Nothing = try await runtime.ask("nodes.use_wallet")
        await settled()
    }

    private static let agreed = "swarmNodeWallets"

    private func hasAgreed(to wallet: String) -> Bool {
        defaults.stringArray(forKey: Self.agreed)?.contains(wallet.lowercased()) == true
    }

    private func agree(to wallet: String) {
        if !hasAgreed(to: wallet) {
            defaults.set((defaults.stringArray(forKey: Self.agreed) ?? []) + [wallet.lowercased()], forKey: Self.agreed)
        }
        settle()
    }

    /// Without a wallet the node may get something again, after the user said
    /// that what it had can be out of reach.
    private func forgetAgreements() { defaults.removeObject(forKey: Self.agreed) }

    // MARK: - How

    private func settleOnce() async {
        let isSwarmOn = settings.swarmNodeEnabled && !isHeld, isRadicleOn = settings.radicleNodeEnabled && !isHeld
        if !isSwarmOn {
            (swarmWait, swarmAddress) = (nil, nil)
            stopLooking()
            await swarm.stop()
        }
        if !isRadicleOn {
            (radicleWait, oldRadicle, isRadicleTheWallets) = (nil, nil, false)
            await radicle.shutdown()
        }
        // Also with both off: that the wallet is gone may not have been heard.
        guard isSwarmOn || isRadicleOn || defaults.object(forKey: Self.agreed) != nil else { return }
        defer { if swarmWait == .later || radicleWait == .later { tryAgain() } }
        do {
            let session = try await runtime.run().session
            let who: Identities = try await runtime.ask("nodes.identities")
            if who.swarm.from == .own { forgetAgreements() }
            async let swarm: Void = isSwarmOn ? settle(who.swarm, session) : ()
            async let radicle: Void = isRadicleOn ? settle(who.radicle, session) : ()
            _ = await (swarm, radicle)
        } catch {
            log.error("nobody says whose the nodes are: \(error.localizedDescription, privacy: .public)")
            if isSwarmOn, swarm.status != .running { swarmWait = .later }
            if isRadicleOn, radicle.status != .running { radicleWait = .later }
            // One that runs may have to be another's by now.
            tryAgain()
        }
    }

    @ObservationIgnored private var trying: Task<Void, Never>?

    /// Nothing may say that it would go better now.
    private func tryAgain() {
        guard trying == nil else { return }
        trying = Task { [weak self, patience] in
            try? await Task.sleep(for: patience * 10)
            self?.trying = nil
            self?.settle()
        }
    }

    /// Whose identity the Swarm node last started with.
    @ObservationIgnored private var swarmStart: CoreNodeStart?

    private func settle(_ who: Identities.Swarm, _ session: CoreSession) async {
        // Ant's own identity is in its folder. What was the wallet's there,
        // the engine has taken off.
        let hasOwn = FileManager.default.fileExists(atPath: config.dataDir.appending(path: "identity.json").path)
        let isAsked = who.address.map { hasOwn && !hasAgreed(to: $0) } ?? false
        func isRight() -> Bool {
            guard swarm.status == .running else { return false }
            guard let address = who.address else { return who.from == .afterUnlock || swarmStart == .own }
            return isAsked ? swarmStart == .own : address.isSame(as: swarm.walletAddress)
        }
        if !isRight() {
            isSwarmSwitching = swarm.status == .running
            swarmAddress = nil
            await swarm.stop()
            // After its unlock, and not before.
            let start = who.from == .afterUnlock ? .afterUnlock : await swarm.start(config, session: session, own: isAsked)
            isSwarmSwitching = false
            swarmStart = start
            swarmWait = Self.wait(after: start)
            guard start.runs else { return stopLooking() }
        }
        swarmWait = nil
        let isWallets = who.address?.isSame(as: swarm.walletAddress) == true
        swarmAddress = isWallets ? swarm.walletAddress : nil
        if isAsked, !isWallets, let wallet = who.address { lookInto(wallet) } else { stopLooking() }
    }

    @ObservationIgnored private var looking: (wallet: String, task: Task<Void, Never>)?

    private func stopLooking() {
        looking?.task.cancel()
        (looking, ownSwarm) = (nil, nil)
    }

    /// Whether the node has anything that the wallet's wouldn't. If it has
    /// nothing, nobody needs to be asked.
    private func lookInto(_ wallet: String) {
        guard looking?.wallet != wallet, ownSwarm?.wallet != wallet || ownSwarm?.holdings == nil else { return }
        stopLooking()
        looking = (wallet, Task { [weak self, patience, look] in
            // Whoever stops it has let go of it.
            defer { if !Task.isCancelled { self?.looking = nil } }
            for turn in 1... {
                let holdings = await look()
                guard !Task.isCancelled, let self, let own = ownAddress(beside: wallet) else { return }
                if let holdings, holdings.isNothing { return agree(to: wallet) }
                // A node that has just started can't tell for a while.
                if holdings != nil || turn >= 20 {
                    ownSwarm = OwnSwarm(address: own, holdings: holdings, wallet: wallet)
                }
                if holdings != nil { return }
                try? await Task.sleep(for: turn < 20 ? patience : patience * 10)
            }
        })
    }

    /// The node's own address, while it still runs under it.
    private func ownAddress(beside wallet: String) -> String? {
        guard swarm.status == .running, !isHeld, !hasAgreed(to: wallet), !wallet.isSame(as: swarm.walletAddress) else {
            return nil
        }
        return swarm.walletAddress
    }

    @ObservationIgnored private var radicleStart: CoreNodeStart?

    private func settle(_ who: Identities.Radicle, _ session: CoreSession) async {
        func isRight() -> Bool {
            guard radicle.status == .running else { return false }
            guard let did = who.did else { return who.from == .afterUnlock || radicleStart == .own }
            return did == radicle.did
        }
        if !isRight() {
            await radicle.shutdown()
            let start = who.from == .afterUnlock ? .afterUnlock : await radicle.start(session: session)
            radicleStart = start
            radicleWait = Self.wait(after: start)
        } else {
            radicleWait = nil
        }
        isRadicleTheWallets = who.from == .wallet && who.did != nil && who.did == radicle.did
        oldRadicle = if let did = who.did, let wallet = who.wallet { OldRadicle(did: did, wallet: wallet) } else { nil }
    }

    /// One that failed says so itself.
    private static func wait(after start: CoreNodeStart) -> Wait? {
        switch start {
        case .afterUnlock: .unlock
        case .unavailable: .later
        case .wallet, .own, .failed: nil
        }
    }

    // MARK: - What the engine says

    nonisolated private struct Identities: Decodable {
        enum From: String, Decodable {
            case wallet, own
            case oldApp = "old_app"
            case afterUnlock = "after_unlock"
        }

        struct Swarm: Decodable { let from: From; let address: String? }
        struct Radicle: Decodable { let from: From; let did, wallet: String? }

        let swarm: Swarm
        let radicle: Radicle
    }
}

private extension String {
    /// As addresses, whatever their case and with `0x` or without.
    func isSame(as other: String) -> Bool { Hex.stripped(self).lowercased() == Hex.stripped(other).lowercased() }
}

extension WalletNodes.Holdings {
    /// As the running node says. Nil: it can't tell yet.
    static func ofTheNode(_ swarm: SwarmNode, _ bee: BeeAPIClient = BeeAPIClient()) async -> Self? {
        guard swarm.walletScan?.isLooking != true,
              let wallet = try? await bee.getJSON("/wallet"),
              // Without a chain it answers zeros for nobody.
              let address = wallet["walletAddress"] as? String, address.isSame(as: swarm.walletAddress),
              let xdai = (wallet["nativeTokenBalance"] as? String).flatMap({ BigUInt($0) }),
              let xbzz = (wallet["bzzBalance"] as? String).flatMap({ BigUInt($0) }),
              let chequebook = wallet["chequebookContractAddress"] as? String,
              let batches = try? await bee.getJSON("/stamps")["stamps"] as? [Any] else { return nil }
        return Self(
            xdai: xdai, xbzz: xbzz,
            hasChequebook: Hex.stripped(chequebook).contains { $0 != "0" }, batches: batches.count
        )
    }
}
