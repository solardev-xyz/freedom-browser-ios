import SwiftData
import XCTest
@testable import Freedom

@MainActor
final class RPCRouterTests: XCTestCase {
    private var permissionContainer: ModelContainer!
    private var permissionStore: PermissionStore!
    private var chainStack: ChainStackBundle!

    override func setUp() async throws {
        permissionContainer = try inMemoryContainer(for: DappPermission.self)
        permissionStore = PermissionStore(context: permissionContainer.mainContext)
        chainStack = try ChainStackBundle()
    }

    private var chains: FakeChains { chainStack.chains }

    private func makeRouter(chain: Chain = .gnosis) -> RPCRouter {
        RPCRouter(chains: chains, permissionStore: permissionStore, activeChain: { chain })
    }

    private func eligibleOrigin() -> OriginIdentity {
        OriginIdentity.from(string: "https://app.uniswap.org")!
    }

    // MARK: - Ineligible origins

    func testIneligibleOriginReturnsUnauthorized() async {
        let router = makeRouter()
        let http = OriginIdentity.from(string: "http://evil.example.com")!
        do {
            _ = try await router.handle(method: "eth_chainId", params: [], origin: http)
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(router.errorPayload(for: error).code, 4100)
        }
    }

    // MARK: - Local-only methods (no RPC)

    func testChainIdReturnsHex() async throws {
        let router = makeRouter()
        let result = try await router.handle(method: "eth_chainId", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? String, "0x64")  // 100
    }

    func testNetVersionReturnsDecimal() async throws {
        let router = makeRouter()
        let result = try await router.handle(method: "net_version", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? String, "100")
    }

    func testEthAccountsEmptyPreConnect() async throws {
        let router = makeRouter()
        let result = try await router.handle(method: "eth_accounts", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? [String], [])
    }

    func testEthAccountsReturnsGrantedAccount() async throws {
        permissionStore.grant(origin: "https://app.uniswap.org", account: "0xabc")
        let router = makeRouter()
        let result = try await router.handle(method: "eth_accounts", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? [String], ["0xabc"])
    }

    // MARK: - RPC-backed reads

    func testAReadSaysWhoAsks() async throws {
        chains.answers["eth_blockNumber"] = ["0xabc"]
        let router = makeRouter()
        let result = try await router.handle(method: "eth_blockNumber", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? String, "0xabc")
        XCTAssertEqual(chains.asked, [
            ChainAsk(chainID: 100, method: "eth_blockNumber", page: "https://app.uniswap.org"),
        ])
    }

    func testGetBalanceRequiresAddress() async {
        let router = makeRouter()
        do {
            _ = try await router.handle(method: "eth_getBalance", params: [], origin: eligibleOrigin())
            XCTFail("expected invalidParams")
        } catch {
            XCTAssertEqual(router.errorPayload(for: error).code, -32602)
        }
    }

    func testGetBalancePassesAddress() async throws {
        chains.answers["eth_getBalance"] = ["0x0de0b6b3a7640000"]
        let router = makeRouter()
        let result = try await router.handle(
            method: "eth_getBalance",
            params: ["0xabc", "latest"],
            origin: eligibleOrigin()
        )
        XCTAssertEqual(result as? String, "0x0de0b6b3a7640000")
        // Without a block it is the latest.
        _ = try await router.handle(method: "eth_getBalance", params: ["0xabc"], origin: eligibleOrigin())
        XCTAssertEqual(chains.asked.map(\.params), [["0xabc", "latest"], ["0xabc", "latest"]])
    }

    /// A page's own objects arrive as it sent them, and so do the answers.
    func testParamsAndAnswersKeepTheirShape() async throws {
        let call: JSONValue = ["to": "0xcontract", "data": "0x70a08231", "accessList": [], "nonce": .null]
        chains.answers["eth_call"] = [["ok": true, "count": .number(3), "none": .null, "list": ["0x1", false]]]
        let result = try await makeRouter().handle(
            method: "eth_call", params: [call.foundation, "latest", true, 25], origin: eligibleOrigin()
        )
        XCTAssertEqual(chains.asked.first?.params, [call, "latest", true, .number(25)])
        XCTAssertEqual(JSONValue(result), chains.answers["eth_call"]?.first)
    }

    // MARK: - Read-only methods (desktop parity)

    /// Desktop `READ_ONLY_METHODS` (src/renderer/lib/dapp-provider.js)
    /// minus the two answered locally. CowSwap broke on
    /// `eth_getTransactionByHash` while iOS only passed three reads.
    private static let desktopReadMethods: [String] = [
        "eth_blockNumber", "eth_getBalance", "eth_getCode", "eth_getStorageAt",
        "eth_getTransactionCount", "eth_getBlockByNumber", "eth_getBlockByHash",
        "eth_getTransactionByHash", "eth_getTransactionReceipt", "eth_call",
        "eth_estimateGas", "eth_gasPrice", "eth_feeHistory", "eth_maxPriorityFeePerGas",
        "eth_getLogs", "eth_getFilterChanges", "eth_getFilterLogs", "eth_newFilter",
        "eth_newBlockFilter", "eth_newPendingTransactionFilter", "eth_uninstallFilter",
        "web3_clientVersion", "web3_sha3",
    ]

    func testReadMethodsMatchDesktop() {
        XCTAssertEqual(RPCRouter.readMethods, Set(Self.desktopReadMethods))
    }

    func testEveryReadMethodReachesTheChainWithItsParams() async throws {
        let hash = "0x" + String(repeating: "ab", count: 32)
        let address = "0x" + String(repeating: "11", count: 20)
        let call: [String: Any] = ["to": address, "data": "0x70a08231"]
        let cases: [(method: String, params: [Any])] = [
            ("eth_blockNumber", []),
            ("eth_getBalance", [address, "latest"]),
            ("eth_getCode", [address, "latest"]),
            ("eth_getStorageAt", [address, "0x0", "latest"]),
            ("eth_getTransactionCount", [address, "pending"]),
            ("eth_getBlockByNumber", ["0x10", false]),
            ("eth_getBlockByHash", [hash, false]),
            ("eth_getTransactionByHash", [hash]),
            ("eth_getTransactionReceipt", [hash]),
            ("eth_call", [call, "latest"]),
            ("eth_estimateGas", [call]),
            ("eth_gasPrice", []),
            ("eth_feeHistory", ["0x4", "latest", [25, 75]]),
            ("eth_maxPriorityFeePerGas", []),
            ("eth_getLogs", [["address": address, "fromBlock": "0x10", "toBlock": "0x20"]]),
            ("eth_getFilterChanges", ["0x1"]),
            ("eth_getFilterLogs", ["0x1"]),
            ("eth_newFilter", [["address": address]]),
            ("eth_newBlockFilter", []),
            ("eth_newPendingTransactionFilter", []),
            ("eth_uninstallFilter", ["0x1"]),
            ("web3_clientVersion", []),
            ("web3_sha3", ["0x68656c6c6f"]),
        ]
        XCTAssertEqual(Set(cases.map(\.method)), RPCRouter.readMethods, "every read method has a case")

        for (method, params) in cases {
            chains.answers[method] = ["0x2a"]
            let result = try await makeRouter().handle(method: method, params: params, origin: eligibleOrigin())
            XCTAssertEqual(result as? String, "0x2a", method)
            XCTAssertEqual(chains.asked.last?.method, method)
            XCTAssertEqual(chains.asked.last?.params, params.map(JSONValue.init(_:)), method)
        }
    }

    func testReadsStillNeedAnEligibleOrigin() async {
        let router = makeRouter()
        let http = OriginIdentity.from(string: "http://evil.example.com")!
        do {
            _ = try await router.handle(method: "eth_getTransactionByHash", params: ["0x1"], origin: http)
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertEqual(router.errorPayload(for: error).code, 4100)
        }
    }

    // MARK: - Gated methods (M5.5+)

    func testConnectSigningAndSendReturnUnauthorized() async {
        let router = makeRouter()
        let gated = [
            "eth_requestAccounts",
            "enable",
            "personal_sign",
            "eth_signTypedData_v4",
            "eth_sendTransaction",
            "wallet_switchEthereumChain",
        ]
        for method in gated {
            do {
                _ = try await router.handle(method: method, params: [], origin: eligibleOrigin())
                XCTFail("expected unauthorized for \(method)")
            } catch {
                XCTAssertEqual(router.errorPayload(for: error).code, 4100, "\(method)")
            }
        }
    }

    // MARK: - Refused methods

    func testRefusedMethodsReturnUnsupported() async {
        let router = makeRouter()
        let refused = ["eth_sign", "eth_signTransaction", "wallet_addEthereumChain", "eth_totallyMadeUp"]
        for method in refused {
            do {
                _ = try await router.handle(method: method, params: [], origin: eligibleOrigin())
                XCTFail("expected method not supported for \(method)")
            } catch {
                XCTAssertEqual(router.errorPayload(for: error).code, 4200, "\(method)")
            }
        }
    }

    // MARK: - RPC error passthrough

    /// A page decodes the reason itself, so it needs the data too.
    func testARevertReachesThePage() async throws {
        chains.failures["eth_call"] = ChainFailure(message: "execution reverted", code: 3, data: "0x08c379a0")
        chains.failures["eth_blockNumber"] = ChainFailure(message: "all chain sources failed")
        let router = makeRouter()
        func failure(_ method: String) async throws -> RPCRouter.ErrorPayload {
            do {
                _ = try await router.handle(method: method, params: [], origin: eligibleOrigin())
                throw ChainFailure.unreadable
            } catch { return router.errorPayload(for: error) }
        }
        let revert = try await failure("eth_call")
        XCTAssertEqual(revert.code, 3)
        XCTAssertEqual(revert.message, "execution reverted")
        XCTAssertEqual(revert.data, "0x08c379a0")
        let other = try await failure("eth_blockNumber")
        XCTAssertEqual(other.code, -32603)
        XCTAssertNil(other.data)
    }

    // MARK: - Onchain app chain pinning

    /// A contract-hosted app's pinned chain wins over the wallet's
    /// global active chain for every read the router serves.
    func testPinnedChainOverridesActiveChain() async throws {
        let pin = OnchainChainPin()
        let router = RPCRouter(
            chains: chains,
            permissionStore: permissionStore,
            activeChain: { .gnosis },
            pinnedChain: { pin.chainID.flatMap { Chain.find(id: $0) } }
        )
        let origin = OriginIdentity.from(string: "web3://0x00000095643CFfA7D9fae407a84dfCB6406456c6/")!
        XCTAssertTrue(origin.isEligibleForWallet)
        let onGnosis = try await router.handle(method: "eth_chainId", params: [], origin: origin) as? String
        XCTAssertEqual(onGnosis, Chain.gnosis.hexChainID)
        pin.chainID = 1
        let pinned = try await router.handle(method: "eth_chainId", params: [], origin: origin) as? String
        XCTAssertEqual(pinned, Chain.mainnet.hexChainID)
        XCTAssertEqual(router.currentChain().id, 1)
        XCTAssertEqual(router.pinnedChain()?.id, 1)
        pin.chainID = nil
        XCTAssertEqual(router.currentChain().id, Chain.gnosis.id)
        XCTAssertNil(router.pinnedChain())
    }
}
