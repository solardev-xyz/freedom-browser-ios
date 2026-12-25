import CoreKit
import Foundation
import MyotisKit
import SwiftData
import UIKit
import web3
import WebKit
@testable import Freedom

/// Builds a `ModelContainer` backed by an ephemeral in-memory store for
/// per-test isolation. Replaces the `ModelConfiguration(isStoredInMemoryOnly:
/// true)` + `ModelContainer(for:configurations:)` boilerplate spread across
/// the SwiftData-backed store tests.
func inMemoryContainer(for models: any PersistentModel.Type...) throws -> ModelContainer {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    return try ModelContainer(for: Schema(models), configurations: config)
}

/// The app's chains, and a wallet on them that reaches no network: a test
/// scripts what `chains` answers. Hold it on the test class, so the container
/// outlives every fetch.
@MainActor
final class ChainStackBundle {
    let container: ModelContainer
    let settings: SettingsStore
    let chainStore: ChainStore
    let chains = FakeChains()
    let light = ScriptedLightClient()
    private(set) lazy var rpc = WalletRPC(chains: chains)

    init(settings: SettingsStore? = nil) throws {
        // A suite of its own: `UserDefaults.standard` is shared across the
        // test process.
        let settings = settings ?? SettingsStore(defaults: UserDefaults(suiteName: "ChainStack-\(UUID().uuidString)")!)
        self.settings = settings
        container = try inMemoryContainer(for: ChainRecord.self)
        chainStore = ChainStore(context: container.mainContext, settings: settings)
    }
}

/// Chain data as a test makes it up.
@MainActor
final class FakeChains: ChainAccess {
    /// By method, one after the other. The last one stays.
    var answers: [String: [JSONValue]] = [:]
    var failures: [String: ChainFailure] = [:]
    var fee: Result<ChainFees, ChainFailure> = .failure(ChainFailure(message: "no fees"))
    var page: Result<ChainDocument, ChainFailure> = .failure(ChainFailure(message: "no page"))
    /// What becomes of a transaction.
    var sending: Result<Bool, ChainFailure> = .success(true)
    var whenSending: (() async -> Void)?
    private(set) var asked: [ChainAsk] = []
    private(set) var sent: [String] = []

    func send(_ transaction: String, chainID _: Int) async throws -> SentTransaction {
        sent.append(transaction)
        await whenSending?()
        return SentTransaction(
            hash: transaction.web3.hexData!.web3.keccak256.web3.hexString, isCertain: try sending.get()
        )
    }

    func sendAgain(_ transaction: String, chainID: Int) async throws -> SentTransaction {
        try await send(transaction, chainID: chainID)
    }

    func read(_ ask: ChainAsk) async throws -> ChainAnswer {
        asked.append(ask)
        if let failure = failures[ask.method] { throw failure }
        guard let answer = answers[ask.method]?.first else { throw ChainFailure(message: "nobody answers \(ask.method)") }
        if answers[ask.method]!.count > 1 { answers[ask.method]!.removeFirst() }
        return ChainAnswer(json: try JSONEncoder().encode(answer), source: .quorum, isVerified: true)
    }

    func fees(chainID _: Int) async throws -> ChainFees { try fee.get() }
    func document(of _: OnchainAppRef) async throws -> ChainDocument { try page.get() }
}

/// Standard hardhat / anvil test mnemonic. Account 0 derives to
/// `0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266`. Used across the wallet
/// + bridge test suite; centralized so vector lookups against external
/// docs match a single source.
let hardhatMnemonic = "test test test test test test test test test test test junk"

/// Address `hardhatMnemonic` derives at m/44'/60'/0'/0/0 — lowercase, as
/// `KeyUtil.recoverPublicKey` returns it.
let hardhatAccount0 = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"

/// One-stop `WalletServices` over a `ChainStackBundle` for wallet-endpoint
/// tests: in-memory permission + auto-approve stores. The containers are
/// returned so callers can keep them alive for the test's duration.
@MainActor
func makeWalletServices(
    vault: Vault,
    bundle: ChainStackBundle
) throws -> (services: WalletServices, containers: [ModelContainer]) {
    let permissionContainer = try inMemoryContainer(for: DappPermission.self)
    let autoApproveContainer = try inMemoryContainer(for: AutoApproveRule.self)
    let services = WalletServices(
        vault: vault,
        rpc: bundle.rpc,
        chainStore: bundle.chainStore,
        permissionStore: PermissionStore(context: permissionContainer.mainContext),
        autoApproveStore: AutoApproveStore(context: autoApproveContainer.mainContext),
        transactionService: TransactionService(vault: vault, rpc: bundle.rpc),
        nameResolver: nameResolver(bundle)
    )
    return (services, [permissionContainer, autoApproveContainer])
}

/// A resolver for tests that look up no name.
@MainActor
func nameResolver(_ bundle: ChainStackBundle) -> NameResolver {
    NameResolver(
        runtime: CoreRuntime { _, _ in throw CoreEnd.failed },
        settings: bundle.settings, chains: bundle.chainStore, myotis: MyotisNode()
    )
}

actor ActorCallTracker {
    private(set) var value: Int = 0
    func increment() { value += 1 }
}

/// Stubs for `VaultCrypto`'s biometric gate. Real `LAContext` would hang
/// waiting for simulator-user interaction; these drive deterministic
/// success / "can't gate" paths.
struct AlwaysAllowPrompter: BiometricPrompter {
    func canPrompt() -> Bool { true }
    func prompt(reason: String) async throws {}
}

struct NeverPrompter: BiometricPrompter {
    func canPrompt() -> Bool { false }
    func prompt(reason: String) async throws {
        throw CancellationError()
    }
}

extension Data {
    /// Lowercase hex, no `0x` prefix. Test vectors in the BIP-39/BIP-32/
    /// Ethereum specs are presented without the prefix, so comparing against
    /// `.web3.hexString` (which prepends `0x`) would force a drop at every
    /// assertion site — this avoids that noise.
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

/// Attaches a hidden WKWebView to the test host's key window — detached
/// WKWebViews get their timers and network throttled, which stalls
/// anything driven from inside the page (used by the OpenLV engine tests).
@MainActor
func attachToKeyWindow(_ webView: WKWebView) {
    UIApplication.shared.connectedScenes
        .compactMap { ($0 as? UIWindowScene)?.keyWindow }
        .first?
        .addSubview(webView)
}

/// Trust as freedom-core gives it to chain data, for tests that need some.
enum TestTrust {
    static func verified(_ method: ENSResolutionMethod = .myotis, label: String = "myotis") -> ENSTrust {
        ENSTrust(
            level: .verified, method: method, block: nil,
            agreed: [label], dissented: [], queried: [label], k: 1, m: 1
        )
    }

    static func direct(host: String = "a.example") -> ENSTrust {
        ENSTrust(
            level: .unverified, method: .direct, block: nil,
            agreed: [host], dissented: [], queried: [host], k: 1, m: 1
        )
    }
}
