import CoreKit
@testable import Freedom
import SwiftData
import web3
import XCTest

/// The update on a phone that has everything the app kept before the engine
/// did (freedom-core's design 0021). The real engine has all of it afterwards.
@MainActor
final class OldAppImportTests: XCTestCase {
    private var context: ModelContext!
    private var container: ModelContainer!
    private var defaults: UserDefaults!
    private var folder: URL!
    private var stores: OldStores!
    private var runtime: CoreRuntime!
    private var wallet: PhoneWallet!
    private var takeover: OldAppImport!
    private var door: EngineDoor!
    private let owner = Owner(hasPasscode: false)
    private let site = "https://app.example"
    private let batch = String(repeating: "ab", count: 32), reference = String(repeating: "cd", count: 32)
    private let time = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "old-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: folder.lastPathComponent)
        container = try ModelContainer(
            for: DappPermission.self, SwarmPermission.self, SwarmFeedRecord.self, SwarmFeedIdentity.self,
            SwarmPublishHistoryRecord.self, RadiclePermission.self, WalletTransactionRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
        stores = OldStores(context: context, defaults: defaults, folder: folder)
    }

    override func tearDown() async throws {
        if let runtime { _ = await door.shut(runtime) }
        defaults.removePersistentDomain(forName: folder.lastPathComponent)
        try? FileManager.default.removeItem(at: folder)
        (takeover, wallet, runtime, stores, context, container) = (nil, nil, nil, nil, nil, nil)
    }

    private func start(hasOldApp: Bool = true) {
        let profile = CoreProfile(
            root: folder.appending(path: "core"), swarmFolder: folder.appending(path: "swarm"), hasOldApp: hasOldApp
        )
        let door = EngineDoor()
        self.door = door
        runtime = CoreRuntime { _, events in
            try door.check()
            return try await CoreSession.open(profile, appVersion: "test", handlers: [:], events: events)
        }
        wallet = PhoneWallet(runtime: runtime, owner: owner)
        takeover = OldAppImport(runtime: runtime, wallet: wallet, stores: stores)
        takeover.tryAgain()
    }

    private func settled(_ line: UInt = #line, isIt: @escaping (OldAppImport.State) -> Bool) async throws {
        for _ in 0..<200 where !isIt(takeover.state) { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(isIt(takeover.state), "\(takeover.state)", line: line)
    }

    private func ask(_ method: String, _ params: JSONValue = [:], as caller: CoreCaller = .chrome) async throws -> JSONValue {
        try await runtime.ask(method, params, as: caller)
    }

    // MARK: - A phone with everything

    private func fill() throws {
        defaults.set(Data("""
        [{"index":0,"name":"Main Wallet","hidden":false},{"index":2,"name":"Savings","hidden":false},\
        {"index":1,"name":"Old one","hidden":true}]
        """.utf8), forKey: WalletDefaults.userWallets)
        defaults.set(2, forKey: WalletDefaults.activeUserWalletIndex)
        defaults.set(100, forKey: WalletDefaults.activeChainID)

        context.insert(DappPermission(origin: site, account: TestPhrase.address, grantedAt: time))
        context.insert(DappPermission(origin: "https://hidden.example", account: TestPhrase.second, grantedAt: time))

        let swarm = SwarmPermission(origin: "app.eth", connectedAt: time)
        swarm.messagingGrantedAt = time
        swarm.feedGrantedAt = time
        context.insert(swarm)
        try Data("""
        {"version":1,"claims":{"\(batch)":{"origin":"app.eth","addedAt":"\(time.ISO8601Format())"}}}
        """.utf8).write(to: folder.appending(path: "swarm-storage-claims.json"))

        let identity = SwarmFeedIdentity(origin: "app.eth", identityMode: .beeWallet, grantedAt: time)
        context.insert(identity)
        let topic = Data("app.eth/news".utf8).web3.keccak256.web3.hexString.dropFirst(2)
        context.insert(SwarmFeedRecord(
            origin: "app.eth", name: "news", topic: String(topic), owner: String(TestPhrase.node.lowercased().dropFirst(2)),
            manifestReference: reference, createdAt: time
        ))

        context.insert(RadiclePermission(origin: site, connectedAt: time))
        let upload = SwarmPublishHistoryRecord(kind: .files, name: "site.tar", origin: "freedom://publish", bytesSize: 345, startedAt: time)
        (upload.status, upload.reference, upload.completedAt) = (.completed, reference, time + 1)
        context.insert(upload)
        let payment = WalletTransactionRecord(
            kind: .walletSend, chainID: 100, txHash: "0x" + reference, fromAddress: TestPhrase.address,
            toAddress: TestPhrase.node, assetAddress: nil, assetSymbol: "xDAI", assetDecimals: 18,
            amount: 1_000_000_000_000_000_000, origin: nil, createdAt: time
        )
        (payment.status, payment.confirmedAt, payment.gasUsed) = (.confirmed, time + 5, "0x5208")
        context.insert(payment)
        try context.save()
    }

    /// What the engine has written down of the takeover.
    private func note() throws -> JSONValue {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        let file = files?.compactMap { $0 as? URL }.first { $0.lastPathComponent == "old-app.json" }
        return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: XCTUnwrap(file)))
    }

    private func keep(_ level: OldVault) throws -> (old: Items, radicle: Items) {
        let old = Items("com.freedom.wallet"), radicle = Items("freedom.radicle")
        try XCTSkipUnless(old.hadNone && radicle.hadNone, "this simulator has a wallet of its own")
        addTeardownBlock {
            old.removeNew()
            radicle.removeNew()
        }
        try level.keep(TestPhrase.words)
        try OldVault.keepRadicle(TestPhrase.radicleKey)
        return (old, radicle)
    }

    func testEverythingIsTakenOver() async throws {
        let (old, radicle) = try keep(.deviceBound)
        try fill()
        XCTAssertTrue(stores.mayHaveAny)
        let copies = Items("baby.freedom.wallet-copy")
        addTeardownBlock { copies.removeNew() }
        start()

        // Nothing goes on without the wallet, and names and the node do.
        let kept = OldWallet(place: .device, address: TestPhrase.address)
        try await settled { $0 == .needsWallet(.init(wallets: [kept])) }
        XCTAssertEqual(wallet.state, .none)
        let before = try await ask("nodes.identities")
        XCTAssertEqual(before["radicle"]?["from"], "old_app")

        try await takeover.open(kept, withCopy: true)
        try await settled { $0 == .done }
        try await wallet.read()
        XCTAssertEqual(wallet.state, .locked, "the next engine asks for a face when the wallet is needed")
        XCTAssertEqual(wallet.accounts.map(\.name), ["Main Wallet", "Savings", "Old one"])
        XCTAssertEqual(wallet.accounts.map(\.index), [0, 2, 1])
        XCTAssertEqual(wallet.hiddenAccounts.map(\.address), [TestPhrase.second])
        XCTAssertEqual(wallet.activeIndex, 2)

        let status = try await ask("old_app.status")
        XCTAssertEqual(status["state"], "done")
        XCTAssertEqual(status["without"], [])
        // The hidden account's site has to ask again.
        XCTAssertEqual(status["taken"]?["dapp"]?["taken"], 1)
        guard case .array(let left)? = status["taken"]?["dapp"]?["left"] else { return XCTFail("\(status)") }
        XCTAssertEqual(left.map { $0["reason"] }, ["hidden"])
        for (store, rows) in ["swarm": 2, "feeds": 2, "radicle": 1, "published": 1, "payments": 1, "manifests": 0, "accounts": 3] {
            XCTAssertEqual(status["taken"]?[store], ["taken": .number(Double(rows)), "left": []], store)
        }
        for (store, key) in [("dapp", site), ("swarm", "app.eth"), ("radicle", site)] {
            let grants = try await ask("approval.grants", ["store": .string(store)])
            guard case .array(let records)? = grants["records"] else { return XCTFail("\(grants)") }
            XCTAssertEqual(records.count, 1, store)
            XCTAssertTrue("\(records)".contains(key), "\(records)")
        }
        let paid = try await ask("payments.get_recent", as: .shell)
        XCTAssertTrue("\(paid)".contains("0x" + reference), "\(paid)")
        let after = try await ask("nodes.identities")
        XCTAssertEqual(after["radicle"]?["from"], "wallet")
        XCTAssertEqual(after["radicle"]?["did"], before["radicle"]?["did"])
        XCTAssertEqual(radicle.new().count, 0)

        // The rows are gone, but for the store that was not taken whole.
        for _ in 0..<100 where try context.fetchCount(FetchDescriptor<WalletTransactionRecord>()) > 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DappPermission>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmFeedRecord>()), 0)
        XCTAssertNil(defaults.object(forKey: WalletDefaults.userWallets))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: "swarm-storage-claims.json").path))

        // The old wallet goes when the new one has opened, not before.
        XCTAssertEqual(old.new().count, 3)
        try await wallet.unlock()
        for _ in 0..<100 where !old.new().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(old.new().count, 0)
        XCTAssertEqual(copies.new().count, 1)
        try await wallet.delete()
    }

    #if targetEnvironment(simulator)
    /// One in the iCloud Keychain stays there: another phone may be using it.
    func testAWalletInTheCloudStaysThere() async throws {
        let (old, _) = try keep(.cloudSynced)
        let copies = Items("baby.freedom.wallet-copy")
        addTeardownBlock { copies.removeNew() }
        start()
        let kept = OldWallet(place: .icloud, address: TestPhrase.address)
        try await settled { $0 == .needsWallet(.init(wallets: [kept])) }
        try await takeover.open(kept, withCopy: true)
        try await settled { $0 == .done }
        try await wallet.unlock()
        XCTAssertTrue(wallet.isGuarded)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(old.new().count, 3)
        // It is a backup too, and the user is told so before the wallet goes.
        for copy in try await wallet.copies().copies { try await wallet.delete(copy) }
        let left = try await wallet.copies()
        XCTAssertEqual(left.copies, [])
        XCTAssertTrue(left.canRestore(wallet.accounts.first))
        XCTAssertFalse(PhoneWallet.Copies().canRestore(wallet.accounts.first))
        try await wallet.delete()
    }
    #endif

    /// iCloud can bring the old wallet to a new phone after the first start.
    /// It is one of the backups then.
    func testAWalletThatComesLate() async throws {
        let old = Items("com.freedom.wallet"), keys = Items("baby.freedom.keystore")
        try XCTSkipUnless(old.hadNone, "this simulator has a wallet of its own")
        let copies = Items("baby.freedom.wallet-copy")
        addTeardownBlock {
            old.removeNew()
            copies.removeNew()
        }
        start(hasOldApp: false)
        try await settled { $0 == .done }
        let none = try await wallet.copies()
        XCTAssertEqual(none.old, [])

        let kept = OldWallet(place: .device, address: TestPhrase.address)
        try OldVault.deviceBound.keep(TestPhrase.words)
        let found = try await wallet.copies()
        XCTAssertEqual(found.onlyOld, [kept])
        try await takeover.open(kept, withCopy: true)
        XCTAssertEqual(wallet.state, .unlocked)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(old.new().count, 3, "it goes once a later engine has opened the new one")
        let both = try await wallet.copies()
        XCTAssertEqual(both.old, [kept])
        XCTAssertEqual(both.onlyOld, [], "it is among the copies now")
        try await runtime.restart()
        try await wallet.unlock()
        for _ in 0..<100 where !old.new().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(old.new().count, 0)

        // The phone was set up from a backup, which has no key.
        try OldVault.deviceBound.keep(TestPhrase.words)
        keys.removeNew()
        try await runtime.restart()
        do {
            try await wallet.unlock()
            XCTFail("there is no key")
        } catch {
            XCTAssertTrue(wallet.hasLostItsKey, "\(error)")
        }
        try await takeover.open(kept, withCopy: true, recovers: true)
        XCTAssertEqual(wallet.state, .unlocked)

        try await wallet.delete(kept)
        XCTAssertEqual(old.new().count, 0)
        try await wallet.delete()
    }

    /// Where nothing needs a wallet, nobody is asked.
    func testAPhoneThatNeverHadAWallet() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        context.insert(RadiclePermission(origin: site, connectedAt: time))
        try context.save()
        start()
        try await settled { $0 == .done }
        let status = try await ask("old_app.status")
        XCTAssertEqual(status["without"], ["accounts", "dapp", "feeds"])
        XCTAssertEqual(status["taken"]?["radicle"]?["taken"], 1)
        XCTAssertEqual(wallet.state, .none)
    }

    /// A wallet that is nowhere, and rows that were for it: the user types
    /// the phrase in, or goes on without.
    func testAWalletThatIsNotThere() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        try fill()
        start()
        try await settled { $0 == .needsWallet(.init()) }
        try await takeover.open(phrase: TestPhrase.words, isOldOne: true, withCopy: false)
        try await settled { $0 == .done }
        try await wallet.read()
        XCTAssertEqual(wallet.accounts.map(\.name), ["Main Wallet", "Savings", "Old one"])
        try await wallet.delete()
    }

    /// The app ends between the two, and the user has said it already.
    func testThePhraseIsStillTheOldOneAfterARestart() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        try fill()
        start()
        try await settled { $0 == .needsWallet(.init()) }
        try await takeover.open(phrase: TestPhrase.words, isOldOne: true, withCopy: false)
        _ = await door.shut(runtime)
        start()
        try await settled { $0 == .needsWallet(.init(isHere: true)) }
        try await wallet.read()
        try await wallet.unlock()
        try await settled { $0 == .done }
        try await wallet.read()
        XCTAssertEqual(wallet.accounts.map(\.name), ["Main Wallet", "Savings", "Old one"])
        try await wallet.delete()
    }

    /// A list of accounts that doesn't read may be of a wallet that is
    /// missing. The user can open that one, and go on without the list.
    func testAListOfAccountsThatDoesNotRead() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        defaults.set(Data("{".utf8), forKey: WalletDefaults.userWallets)
        start()
        try await settled { $0 == .needsWallet(.init()) }
        try await takeover.open(phrase: TestPhrase.words, isOldOne: true, withCopy: false)
        try await settled { if case .failed(let failure) = $0 { failure.loss == .store(.accounts) } else { false } }
        takeover.skip()
        try await settled { $0 == .done }
        try await wallet.read()
        XCTAssertEqual(wallet.accounts.map(\.index), [0])
        try await wallet.delete()
    }

    /// The user goes back to the old app for a while. What it writes then,
    /// nobody has taken.
    func testWhatTheOldAppWritesLaterStays() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        context.insert(RadiclePermission(origin: site, connectedAt: time))
        try context.save()
        start()
        try await settled { $0 == .done }
        for _ in 0..<100 where try context.fetchCount(FetchDescriptor<RadiclePermission>()) > 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RadiclePermission>()), 0)
        _ = await door.shut(runtime)

        let claims = folder.appending(path: "swarm-storage-claims.json")
        try Data("""
        {"version":1,"claims":{"\(batch)":{"origin":"app.eth","addedAt":"\(time.ISO8601Format())"}}}
        """.utf8).write(to: claims)
        context.insert(RadiclePermission(origin: "https://later.example", connectedAt: time))
        let connected = SwarmPermission(origin: "app.eth", connectedAt: time)
        context.insert(connected)
        context.insert(SwarmFeedIdentity(origin: "app.eth", identityMode: .beeWallet, grantedAt: time))
        let before = try OldAppImport.digest(stores.rows(of: .swarm))
        connected.feedGrantedAt = time
        try context.save()
        // Also if the app ended before it had removed what was taken. Then
        // one changed store keeps the others: they are about each other.
        let swarm = try OldAppImport.digest(stores.rows(of: .swarm) + stores.notInRows(of: .swarm))
        for left in [
            nil, ["swarm": "other rows", "radicle": "other rows"], ["swarm": swarm, "radicle": "other rows"],
            ["swarm": before],
        ] {
            left.map { defaults.set($0, forKey: "oldAppTakenRows") }
            start()
            try await settled { $0 == .done }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(FileManager.default.fileExists(atPath: claims.path))
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 1)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<RadiclePermission>()), 1)
            XCTAssertEqual(defaults.dictionary(forKey: "oldAppTakenRows")?.count ?? 0, 0)
            _ = await door.shut(runtime)
        }
    }

    /// What can't be removed at once is tried again, if nothing has come to
    /// what was.
    func testWhatCannotGoYetGoesLater() async throws { try await removeTwice(writes: false) }
    func testWhatComesInBetweenStays() async throws { try await removeTwice(writes: true) }

    private func removeTwice(writes: Bool) async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        let claims = folder.appending(path: "swarm-storage-claims.json")
        let claim = #"{"version":1,"claims":{"\#(batch)":{"origin":"app.eth","addedAt":"\#(time.ISO8601Format())"}}}"#
        try Data(claim.utf8).write(to: claims)
        context.insert(SwarmPermission(origin: "app.eth", connectedAt: time))
        context.insert(RadiclePermission(origin: site, connectedAt: time))
        try context.save()
        // Nothing leaves the folder for now.
        try FileManager.default.createDirectory(at: folder.appending(path: "core"), withIntermediateDirectories: true)
        chmod(folder.path, 0o500)
        defer { chmod(folder.path, 0o700) }
        start()
        try await settled { $0 == .done }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(FileManager.default.fileExists(atPath: claims.path))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<RadiclePermission>()), 0)
        _ = await door.shut(runtime)
        chmod(folder.path, 0o700)
        if writes {
            context.insert(RadiclePermission(origin: site, connectedAt: time))
            try context.save()
        }
        start()
        try await settled { $0 == .done }
        if writes {
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(FileManager.default.fileExists(atPath: claims.path))
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 1)
            return
        }
        for _ in 0..<100 where try context.fetchCount(FetchDescriptor<SwarmPermission>()) > 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: claims.path))
    }

    /// Nobody asks for a face behind the user's back.
    func testNothingIsAskedWhileTheAppIsAway() async throws {
        final class Leaving: CoreListener {
            weak var runtime: CoreRuntime?
            func began(_: CoreRuntime.Run) {}
            func ended(_: CoreEnd) {}
            func heard(_ event: CoreEvent) { if event.name == "vault.unlocked" { runtime?.left() } }
        }

        let (old, _) = try keep(.deviceBound)
        let copies = Items("baby.freedom.wallet-copy")
        addTeardownBlock { copies.removeNew() }
        start()
        let kept = OldWallet(place: .device, address: TestPhrase.address)
        try await settled { $0 == .needsWallet(.init(wallets: [kept])) }
        try await takeover.open(kept, withCopy: true)
        try await settled { $0 == .done }
        try await wallet.read()
        // The copy is lost, and the phone has a passcode from now on.
        copies.removeNew()
        owner.hasPasscode = true
        let leaving = Leaving()
        leaving.runtime = runtime
        runtime.add(leaving)
        try await wallet.unlock()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(owner.confirmed.filter { $0 == "Back up your wallet" }, [])
        XCTAssertEqual(old.new().count, 3, "the old one stays until there is a copy")

        runtime.returned()
        leaving.runtime = nil
        await wallet.lock()
        try await wallet.unlock()
        for _ in 0..<100 where !old.new().isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(old.new().count, 0)
        XCTAssertEqual(copies.new().count, 1)
        XCTAssertEqual(owner.confirmed.filter { $0 == "Back up your wallet" }.count, 1)
        try await wallet.delete()
    }

    func testGoingOnWithoutTheWallet() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        try fill()
        start()
        try await settled { $0 == .needsWallet(.init()) }
        takeover.goOnWithoutWallet()
        try await settled { $0 == .done }
        let status = try await ask("old_app.status")
        XCTAssertEqual(status["without"], ["accounts", "dapp", "feeds"])
        XCTAssertNotNil(defaults.object(forKey: WalletDefaults.userWallets), "what wasn't taken stays where it is")
    }

    /// What doesn't read is said, tried again, and left only if the user
    /// wants that. The claims of the batches are never forgotten.
    func testWhatDoesNotRead() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        let claims = folder.appending(path: "swarm-storage-claims.json")
        let manifests = folder.appending(path: "swarm-manifest-grants.json")
        try Data("{".utf8).write(to: claims)
        try Data("[]".utf8).write(to: manifests)
        start()
        func failed(at loss: OldAppImport.Failure.Loss) -> (OldAppImport.State) -> Bool {
            { if case .failed(let failure) = $0 { failure.loss == loss } else { false } }
        }
        try await settled(isIt: failed(at: .claims))
        takeover.tryAgain()
        try await settled(isIt: failed(at: .claims))
        takeover.skip()
        try await settled(isIt: failed(at: .store(.manifests)))
        try FileManager.default.removeItem(at: manifests)
        takeover.tryAgain()
        try await settled { $0 == .done }
        let status = try await ask("old_app.status")
        XCTAssertEqual(status["taken"]?["swarm"]?["taken"], 0)
        XCTAssertEqual(try note()["claims_lost"], true)
        // It may read another time, and nothing else has it.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(FileManager.default.fileExists(atPath: claims.path))
        XCTAssertEqual(status["taken"]?["manifests"]?["taken"], 0)
    }

    /// The engine refuses all of the claims for one it can't read, and it
    /// doesn't go on without the store.
    func testAClaimTheEngineDoesNotTake() async throws { try await goOnWithoutClaims("abc") }
    func testAClaimNoRequestHolds() async throws { try await goOnWithoutClaims(String(repeating: "a", count: 1 << 20)) }

    private func goOnWithoutClaims(_ bad: String) async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        let claims = folder.appending(path: "swarm-storage-claims.json")
        let claim = #"{"version":1,"claims":{"\#(bad)":{"origin":"app.eth","addedAt":"\#(time.ISO8601Format())"}}}"#
        try Data(claim.utf8).write(to: claims)
        context.insert(SwarmPermission(origin: "app.eth", connectedAt: time))
        try context.save()
        start()
        try await settled { if case .failed(let failure) = $0 { failure.loss == .claims } else { false } }
        takeover.skip()
        try await settled { $0 == .done }
        let status = try await ask("old_app.status")
        XCTAssertEqual(status["taken"]?["swarm"], ["taken": 1, "left": [["row": .null, "reason": "claims"]]])
        XCTAssertEqual(status["without"], ["accounts", "dapp", "feeds"])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(FileManager.default.fileExists(atPath: claims.path))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 1)
    }

    /// Nor does it if the sites are what doesn't go.
    func testASiteThatDoesNotGo() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        // No request holds this one.
        context.insert(SwarmPermission(origin: String(repeating: "a", count: 1 << 20), connectedAt: time))
        try context.save()
        start()
        try await settled { if case .failed(let failure) = $0 { failure.loss == .store(.swarm) } else { false } }
        takeover.skip()
        try await settled { $0 == .done }
        let status = try await ask("old_app.status")
        XCTAssertEqual(status["taken"]?["swarm"], ["taken": 0, "left": [["row": .null, "reason": "claims"]]])
        XCTAssertEqual(status["without"], ["accounts", "dapp", "feeds"])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SwarmPermission>()), 1)
    }

    /// More than one request holds.
    func testALongHistory() async throws {
        try XCTSkipUnless(Items("com.freedom.wallet").hadNone, "this simulator has a wallet of its own")
        for number in 0..<3_000 {
            let upload = SwarmPublishHistoryRecord(kind: .data, name: "\(number)", origin: site, startedAt: time + Double(number))
            (upload.status, upload.errorMessage) = (.failed, String(repeating: "e", count: 200))
            context.insert(upload)
        }
        try context.save()
        start()
        try await settled { $0 == .done }
        let status = try await ask("old_app.status")
        XCTAssertEqual(status["taken"]?["published"]?["taken"], 3_000)
    }
}
