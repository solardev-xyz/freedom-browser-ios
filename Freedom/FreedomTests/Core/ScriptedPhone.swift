import CoreKit
@testable import Freedom
import Foundation
import Synchronization
import web3
import XCTest

/// Whether a test may still open an engine. What was asked late would open
/// one more after the last, which the next test finds running.
@MainActor
final class EngineDoor {
    private(set) var isShut = false

    /// Ends the engine that runs, for good.
    func shut(_ runtime: CoreRuntime) async -> CoreEnd? {
        let last = try? await runtime.run().session
        isShut = true
        return await last?.close()
    }

    func check() throws { if isShut { throw CoreEnd.closed } }
}

/// The real engine with a wallet of the tests' own phrase, on a phone
/// without a passcode, Gnosis Chain with one server to it, and a Swarm node.
@MainActor
final class ScriptedPhone {
    let node = ScriptedNode()
    let runtime: CoreRuntime
    let wallet: PhoneWallet
    let chains: CoreChain
    let pages: CorePages
    let sites: SiteConnections
    let payments: Payments
    let gateway: ScriptedSwarm
    let swarm: SwarmPages
    let swarmSites: SwarmSites
    let swarmStores: SwarmStores
    let publisher: SwarmPublisher
    let radicle: RadiclePages
    let radicleSites: RadicleSites
    let repositories = ScriptedRadicle()
    let world = SwarmWorld()
    /// The network the user has selected.
    var selected: Int { choice.chain }

    /// What else there is of Swarm, but for the node's API.
    final class SwarmWorld {
        var phase = SwarmNodePhase.ready
        var whyNotPublishing: String?
        /// By their addresses; there are no others.
        let manifests = Shared<[String: String]>([:])
        let manifestsRead = Shared<[String]>([])
        /// A node has eight at most, for all pages.
        var sockets: [String: StubSubscriptionHandle] = [:]
        /// Why the user was sent to the publishing setup.
        var setUps: [String] = []

        nonisolated deinit {}
    }

    private final class Choice {
        var chain = 100
        weak var pages: CorePages?
        weak var chains: CoreChain?
    }

    private let choice = Choice()
    private let door = EngineDoor()
    private let folder: URL
    private let stack: ChainStackBundle

    /// With a server, the chain is that one's.
    init(phrase: String = TestPhrase.words, server: String? = nil) async throws {
        stack = try ChainStackBundle()
        stack.light.isReady = false
        stack.chainStore.updateRPCURLs(forChainID: 100, [server ?? "https://node.example"])
        var policy = stack.chainStore.policy(forChainID: 100)
        (policy.readOrder, policy.broadcastOrder) = ([.direct], [.direct])
        stack.chainStore.updatePolicy(forChainID: 100, policy)

        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "phone-\(UUID().uuidString)", directoryHint: .isDirectory)
        let profile = CoreProfile(root: folder, swarmFolder: folder.appending(path: "swarm"), hasOldApp: false)
        let http = server == nil ? StubHTTP.client { [node] in await node.answer($0, $1) } : CoreHTTP()
        let shell = CoreShell(settings: stack.settings, myotis: stack.light, prover: ScriptedProver(), http: http)
        let choice = choice
        let pages = CorePages(settings: .init(
            networks: {
                [
                    .init(id: 1, name: "Ethereum", symbol: "ETH", isAvailable: true),
                    .init(id: 100, name: "Gnosis Chain", symbol: "xDAI", isAvailable: true),
                    .init(id: 10, name: "Optimism", symbol: "ETH", isAvailable: false),
                ]
            },
            selected: { choice.chain },
            select: { choice.chain = $0; choice.pages?.networkChanged(to: $0) },
            settle: { try await choice.chains?.settle() }
        ))
        choice.pages = pages
        self.pages = pages
        gateway = try await ScriptedSwarm()
        let world = world
        let subscriptions = SwarmSubscriptionRegistry { kind, key, _ in
            let socket = StubSubscriptionHandle()
            if world.sockets.values.count(where: { !$0.cancelled }) >= 8 { socket.establishError = .nodeSubscriptionLimit }
            world.sockets["\(kind):\(key)"] = socket
            return socket
        }
        let parents = SwarmParents()
        let swarmShell = SwarmShell(
            door: SwarmDoor(
                phase: { world.phase }, whyNotPublishing: { world.whyNotPublishing }, patience: .milliseconds(300)
            ),
            gateway: SwarmGateway(address: gateway.address), parents: parents,
            unsubscribe: { await subscriptions.cancel($0) }
        )
        let handlers = pages.handlers.merging(swarmShell.handlers) { $1 }
        runtime = CoreRuntime { [door] endpoints, events in
            try door.check()
            return try await CoreSession.open(
                profile, appVersion: "test", handlers: shell.handlers(endpoints).merging(handlers) { $1 }, events: events
            )
        }
        pages.use(runtime)
        chains = CoreChain(
            runtime: runtime, setups: Derived { [stack] in ChainSetup.all(in: stack.chainStore, stack.settings) },
            myotis: stack.light
        )
        choice.chains = chains
        wallet = PhoneWallet(runtime: runtime, owner: Owner(hasPasscode: false))
        sites = SiteConnections(runtime: runtime, wallet: wallet, pages: pages)
        payments = Payments(runtime: runtime, chains: chains, wallet: wallet)
        swarmSites = SwarmSites(runtime: runtime, pages: pages, subscriptions: subscriptions)
        swarmStores = SwarmStores(runtime: runtime)
        publisher = SwarmPublisher(stores: swarmStores, parents: parents)
        swarm = SwarmPages(
            runtime: runtime, pages: pages, sites: swarmSites, wallet: wallet, parents: parents,
            subscriptions: subscriptions,
            readManifest: { [manifests = world.manifests, read = world.manifestsRead] url in
                read.now.append(url.absoluteString)
                guard let text = manifests.now[url.absoluteString] else { return (404, Data()) }
                return (200, Data(text.utf8))
            },
            setUp: { world.setUps.append($0) }
        )
        radicleSites = RadicleSites(runtime: runtime, pages: pages)
        radicle = RadiclePages(
            pages: pages, sites: radicleSites, node: repositories, fetches: repositories,
            whyNot: { [repositories] in repositories.whyNot }, whyNoRoom: { [repositories] _ in repositories.whyNoRoom }
        )
        _ = try await wallet.restore(phrase: phrase, withCopy: false)
    }

    /// The wallet's key is in the simulator's Keychain until it is deleted.
    func end() async {
        try? await wallet.delete()
        _ = await door.shut(runtime)
        gateway.stop()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// A node, and the chain behind it.
nonisolated final class ScriptedNode: Sendable {
    enum Taking: Sendable {
        case takes
        case refuses(code: Int, String)
        /// It has it, and breaks off before it says so. Nobody knows.
        case breaksOff
        /// It has it, and doesn't get to say so.
        case keepsQuiet
    }

    struct Chain: Sendable {
        var count = 7
        /// Per unit of gas.
        var baseFee = 1_000_000_000
        var tip = 100_000_000
        var estimate = 21_000
        var taking = Taking.takes
        var isGone = false
        /// What it was given.
        var sent: [String] = []
        /// What of it is in a block, and whether it worked.
        var mined: [String: Bool] = [:]
        var seen: [String] = []
    }

    private let chain = Mutex(Chain())

    func change(_ change: (inout Chain) -> Void) { chain.withLock { change(&$0) } }
    var sent: [String] { chain.withLock(\.sent) }
    var seen: [String] { chain.withLock(\.seen) }

    static func hash(of raw: String) -> String { raw.web3.hexData!.web3.keccak256.web3.hexString }

    func answer(_ request: URLRequest, _ body: Data) async -> StubHTTP.Answer? {
        guard request.url?.host() == "node.example", let ask = JSONValue(text: String(decoding: body, as: UTF8.self)),
              let method = ask["method"]?.string, let id = ask["id"], case .array(let params)? = ask["params"] else { return nil }
        let result: Result<JSONValue, Refusal>? = chain.withLock { chain in
            chain.seen.append(method)
            if chain.isGone { return nil }
            return Self.result(method, params, &chain)
        }
        guard let result else {
            // Nobody there, or nobody any more.
            guard method == "eth_sendRawTransaction", !chain.withLock(\.isGone) else { return nil }
            if case .keepsQuiet = chain.withLock(\.taking) { try? await Task.sleep(for: .seconds(60)) }
            var lost = StubHTTP.Answer()
            (lost.status, lost.breaksOff) = (nil, .networkConnectionLost)
            return lost
        }
        var answer: [String: JSONValue] = ["jsonrpc": "2.0", "id": id]
        switch result {
        case .success(let result): answer["result"] = result
        case .failure(let refusal):
            answer["error"] = ["code": .number(Double(refusal.code)), "message": .string(refusal.message)]
        }
        return .init(200, String(decoding: try! JSONEncoder().encode(JSONValue.object(answer)), as: UTF8.self))
    }

    private struct Refusal: Error { let code: Int; let message: String }

    private static func hex(_ number: Int) -> JSONValue { .string("0x" + String(number, radix: 16)) }

    private static func result(_ method: String, _ params: [JSONValue], _ chain: inout Chain) -> Result<JSONValue, Refusal>? {
        let block = "0x" + String(repeating: "b1", count: 32)
        switch method {
        case "eth_chainId": return .success("0x64")
        case "eth_blockNumber": return .success("0x1000")
        case "eth_getTransactionCount": return .success(hex(chain.count))
        case "eth_estimateGas": return .success(hex(chain.estimate))
        case "eth_gasPrice": return .success(hex(chain.baseFee + chain.tip))
        case "eth_maxPriorityFeePerGas": return .success(hex(chain.tip))
        case "eth_getBlockByNumber":
            return .success([
                "number": "0x1000", "hash": .string(block), "parentHash": .string(block),
                "timestamp": hex(Int(Date.now.timeIntervalSince1970)), "baseFeePerGas": hex(chain.baseFee),
                "gasLimit": "0x1000000", "gasUsed": "0x800000", "transactions": [],
            ])
        case "eth_sendRawTransaction":
            guard let raw = params.first?.string else { return .failure(.init(code: -32602, message: "no transaction")) }
            chain.sent.append(raw)
            switch chain.taking {
            case .takes: return .success(.string(hash(of: raw)))
            case .refuses(let code, let message): return .failure(.init(code: code, message: message))
            case .breaksOff, .keepsQuiet: return nil
            }
        case "eth_getTransactionReceipt":
            guard let hash = params.first?.string, let worked = chain.mined[hash] else { return .success(.null) }
            return .success([
                "transactionHash": .string(hash), "blockNumber": "0xfff", "blockHash": .string(block),
                "transactionIndex": "0x0", "status": worked ? "0x1" : "0x0", "gasUsed": "0x5208",
                "effectiveGasPrice": hex(chain.baseFee + chain.tip), "logs": [], "type": "0x2",
            ])
        case "eth_getTransactionByHash": return .success(.null)
        default: return .failure(.init(code: -32601, message: "the method \(method) does not exist"))
        }
    }
}
