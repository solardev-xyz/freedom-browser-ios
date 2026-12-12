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

    // MARK: - Stub infra (mirror of TransactionServiceTests' StubRPC)

    private final class StubRPC: @unchecked Sendable {
        var responses: [String: [Data]] = [:]
        private(set) var capturedBodies: [Data] = []

        var transport: WalletRPC.Transport {
            { [weak self] _, body in
                guard let self else { throw URLError(.cancelled) }
                self.capturedBodies.append(body)
                let parsed = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let method = parsed?["method"] as? String ?? ""
                guard var queue = self.responses[method], !queue.isEmpty else {
                    throw URLError(.unknown)
                }
                let next = queue.removeFirst()
                self.responses[method] = queue
                return next
            }
        }
    }

    private func makeRouter(stub: StubRPC, chain: Chain = .gnosis) -> RPCRouter {
        let registry = chainStack.registry
        registry.walletRPC = WalletRPC(registry: registry, transport: stub.transport)
        return RPCRouter(
            registry: registry,
            permissionStore: permissionStore,
            activeChain: { chain }
        )
    }

    private func eligibleOrigin() -> OriginIdentity {
        OriginIdentity.from(string: "https://app.uniswap.org")!
    }

    // MARK: - Ineligible origins

    func testIneligibleOriginReturnsUnauthorized() async {
        let router = makeRouter(stub: StubRPC())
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
        let router = makeRouter(stub: StubRPC(), chain: .gnosis)
        let result = try await router.handle(method: "eth_chainId", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? String, "0x64")  // 100
    }

    func testNetVersionReturnsDecimal() async throws {
        let router = makeRouter(stub: StubRPC(), chain: .gnosis)
        let result = try await router.handle(method: "net_version", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? String, "100")
    }

    func testEthAccountsEmptyPreConnect() async throws {
        let router = makeRouter(stub: StubRPC())
        let result = try await router.handle(method: "eth_accounts", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? [String], [])
    }

    func testEthAccountsReturnsGrantedAccount() async throws {
        permissionStore.grant(origin: "https://app.uniswap.org", account: "0xabc")
        let router = makeRouter(stub: StubRPC())
        let result = try await router.handle(method: "eth_accounts", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? [String], ["0xabc"])
    }

    // MARK: - RPC-backed reads

    func testBlockNumberGoesThroughWalletRPC() async throws {
        let stub = StubRPC()
        stub.responses = ["eth_blockNumber": [try rpcResult("0xabc")]]
        let router = makeRouter(stub: stub)
        let result = try await router.handle(method: "eth_blockNumber", params: [], origin: eligibleOrigin())
        XCTAssertEqual(result as? String, "0xabc")
    }

    func testGetBalanceRequiresAddress() async {
        let router = makeRouter(stub: StubRPC())
        do {
            _ = try await router.handle(method: "eth_getBalance", params: [], origin: eligibleOrigin())
            XCTFail("expected invalidParams")
        } catch {
            XCTAssertEqual(router.errorPayload(for: error).code, -32602)
        }
    }

    func testGetBalancePassesAddress() async throws {
        let stub = StubRPC()
        stub.responses = ["eth_getBalance": [try rpcResult("0x0de0b6b3a7640000")]]
        let router = makeRouter(stub: stub)
        let result = try await router.handle(
            method: "eth_getBalance",
            params: ["0xabc", "latest"],
            origin: eligibleOrigin()
        )
        XCTAssertEqual(result as? String, "0x0de0b6b3a7640000")
    }

    func testEthCallPassesThroughArbitraryParams() async throws {
        let stub = StubRPC()
        stub.responses = ["eth_call": [try rpcResult("0xdeadbeef")]]
        let router = makeRouter(stub: stub)
        let callObj: [String: Any] = ["to": "0xcontract", "data": "0x70a08231"]
        let result = try await router.handle(
            method: "eth_call",
            params: [callObj, "latest"],
            origin: eligibleOrigin()
        )
        XCTAssertEqual(result as? String, "0xdeadbeef")

        // The untyped passthrough must preserve the caller's params dict.
        let body = try XCTUnwrap(stub.capturedBodies.last)
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let params = try XCTUnwrap(parsed["params"] as? [Any])
        let sentCallObj = try XCTUnwrap(params.first as? [String: Any])
        XCTAssertEqual(sentCallObj["to"] as? String, "0xcontract")
        XCTAssertEqual(sentCallObj["data"] as? String, "0x70a08231")
        XCTAssertEqual(params.last as? String, "latest")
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
            let stub = StubRPC()
            // Every source the router may ask answers the same.
            stub.responses = [method: Array(repeating: try rpcResult("0x2a"), count: 8)]
            let router = makeRouter(stub: stub)
            let result = try await router.handle(method: method, params: params, origin: eligibleOrigin())
            XCTAssertEqual(result as? String, "0x2a", method)

            let body = try XCTUnwrap(stub.capturedBodies.last, method)
            let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(parsed["method"] as? String, method)
            XCTAssertEqual((parsed["params"] as? [Any])?.count, params.count, method)
        }
    }

    func testTransactionByHashReturnsTheTransaction() async throws {
        let hash = "0x" + String(repeating: "cd", count: 32)
        let tx: [String: Any] = ["hash": hash, "blockNumber": NSNull(), "nonce": "0x7"]
        let envelope = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "result": tx])
        let stub = StubRPC()
        stub.responses = ["eth_getTransactionByHash": Array(repeating: envelope, count: 8)]
        let router = makeRouter(stub: stub)
        let result = try await router.handle(method: "eth_getTransactionByHash", params: [hash], origin: eligibleOrigin())
        let object = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(object["hash"] as? String, hash)

        let body = try XCTUnwrap(stub.capturedBodies.last)
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(parsed["params"] as? [String], [hash])
    }

    func testReadsStillNeedAnEligibleOrigin() async {
        let router = makeRouter(stub: StubRPC())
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
        let router = makeRouter(stub: StubRPC())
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
        let router = makeRouter(stub: StubRPC())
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

    /// EIP-474 execution reverts short-circuit and pass through to the
    /// dapp so it can surface the revert reason.
    func testProviderRevertSurfacesCodeAndMessage() async throws {
        let stub = StubRPC()
        let errorEnvelope = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "error": [
                "code": -32000,
                "message": "execution reverted",
                "data": "0x08c379a000000000000000000000000000000000000000000000000000000000",
            ],
        ])
        stub.responses = ["eth_call": [errorEnvelope]]
        let router = makeRouter(stub: stub)
        do {
            _ = try await router.handle(
                method: "eth_call",
                params: [["to": "0xcontract", "data": "0x"], "latest"],
                origin: eligibleOrigin()
            )
            XCTFail("expected rpc error")
        } catch {
            let payload = router.errorPayload(for: error)
            XCTAssertEqual(payload.code, -32000)
            XCTAssertEqual(payload.message, "execution reverted")
        }
    }

    // MARK: - Onchain app chain pinning

    /// A contract-hosted app's pinned chain wins over the wallet's
    /// global active chain for every read the router serves.
    func testPinnedChainOverridesActiveChain() async throws {
        let stub = StubRPC()
        let registry = chainStack.registry
        registry.walletRPC = WalletRPC(registry: registry, transport: stub.transport)
        let pin = OnchainChainPin()
        let router = RPCRouter(
            registry: registry,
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
