import BigInt
import Synchronization
import XCTest
import web3
@testable import Freedom

@MainActor
final class TransactionServiceTests: XCTestCase {
    private var service: String = ""
    private var chainStack: ChainStackBundle!

    override func setUp() async throws {
        try await super.setUp()
        service = "com.freedom.wallet.test.\(UUID().uuidString)"
        chainStack = try ChainStackBundle()
    }

    override func tearDown() async throws {
        try VaultCrypto(service: service).wipe()
    }

    /// Hardhat default — known-address account 0 lets us sanity-check the
    /// signing path against real cryptographic output.
    private let hardhatMnemonic = "test test test test test test test test test test test junk"

    private func makeUnlockedVault() async throws -> Vault {
        let mnemonic = try Mnemonic(phrase: hardhatMnemonic)
        let crypto = VaultCrypto(service: service, preferred: .deviceBound)
        let vault = Vault(crypto: crypto)
        try await vault.create(mnemonic: mnemonic)
        return vault
    }

    private var chains: FakeChains { chainStack.chains }

    private func makeService(vault: Vault) -> TransactionService {
        TransactionService(vault: vault, rpc: chainStack.rpc)
    }

    // MARK: - prepare

    func testPrepareParallelizesCallsAndComputesMaxFee() async throws {
        let vault = try await makeUnlockedVault()
        chains.answers = ["eth_getTransactionCount": ["0xa"], "eth_estimateGas": ["0x5208"]]
        // The floor above the base fee is `GasOracleTests`'.
        chains.fee = .success(ChainFees(gasPrice: 2_000_000_000, baseFee: 1))
        let service = makeService(vault: vault)
        let quote = try await service.prepare(
            from: EthereumAddress("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"),
            to: EthereumAddress("0x70997970C51812dc3A010C7d01b50e0d17dc79C8"),
            valueWei: BigUInt("de0b6b3a7640000", radix: 16)!,  // 1 xDAI
            data: Data(),
            on: .gnosis
        )

        XCTAssertEqual(quote.nonce, 10)
        XCTAssertEqual(quote.gasPrice, BigUInt(2_000_000_000))
        XCTAssertEqual(quote.gasLimit, BigUInt(21_000))
        XCTAssertEqual(quote.maxFeeWei, BigUInt(2_000_000_000) * BigUInt(21_000))

        let estimate = try XCTUnwrap(chains.asked.first { $0.method == "eth_estimateGas" })
        XCTAssertEqual(estimate.params, [[
            "from": "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266", "to": "0x70997970c51812dc3a010c7d01b50e0d17dc79c8",
            "value": "0xde0b6b3a7640000", "data": "0x",
        ]])
        XCTAssertEqual(chains.asked.map(\.method).sorted(), ["eth_estimateGas", "eth_getTransactionCount"])
    }

    // MARK: - send

    /// Diagnostic: EIP-155 requires v = chainId*2 + 35 + recid. For Gnosis
    /// (chainId=100) that's 235 or 236. If this test fails with v=208/209,
    /// Argent's legacy-tx signing is mis-encoding v for non-mainnet chains.
    /// We decode from raw RLP bytes since SignedTransaction.v is internal.
    /// The estimate's failure for want of money is
    /// `TransactionService.Error.insufficientBalance`.
    func testPrepareMapsInsufficientFundsToDomainError() async throws {
        let vault = try await makeUnlockedVault()
        chains.answers["eth_getTransactionCount"] = ["0xa"]
        chains.fee = .success(ChainFees(gasPrice: 2_000_000_000, baseFee: 1))
        chains.failures["eth_estimateGas"] = ChainFailure(
            message: "err: insufficient funds for gas * price + value", code: -32000
        )
        let service = makeService(vault: vault)

        do {
            _ = try await service.prepare(
                from: EthereumAddress("0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"),
                to: EthereumAddress("0x70997970C51812dc3A010C7d01b50e0d17dc79C8"),
                valueWei: BigUInt("de0b6b3a7640000", radix: 16)!,
                data: Data(),
                on: .gnosis
            )
            XCTFail("expected .insufficientBalance")
        } catch TransactionService.Error.insufficientBalance {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testSignedVIsEIP155ValidForGnosis() async throws {
        let vault = try await makeUnlockedVault()
        let hdKey = try vault.signingKey(at: .mainUser)
        let account = try EthereumAccount(
            keyStorage: HDKeyStorage(privateKey: hdKey.privateKey)
        )
        let tx = EthereumTransaction(
            from: EthereumAddress(try hdKey.ethereumAddress),
            to: EthereumAddress("0x70997970C51812dc3A010C7d01b50e0d17dc79C8"),
            value: BigUInt(10).power(15),
            data: Data(),
            nonce: 0,
            gasPrice: BigUInt(2_000_000_000),
            gasLimit: BigUInt(21_000),
            chainId: 100
        )
        let signed = try account.sign(transaction: tx)
        let raw = try XCTUnwrap(signed.raw)
        // RLP-encoded legacy tx ends with [v, r, s]. r and s each serialize
        // as 0xa0 + 32 bytes = 33 bytes. The byte before that 66-byte tail
        // is v's value (RLP single-byte for v≤127, or the byte after an
        // 0x81 prefix for v≥128 — either way the last byte IS v).
        let vByte = try XCTUnwrap(raw.dropLast(66).last)
        let v = Int(vByte)
        XCTAssertTrue(
            v == 235 || v == 236,
            "expected EIP-155 v for chainId 100 (235 or 236), got \(v) (raw last-32: \(raw.suffix(100).map { String(format: "%02x", $0) }.joined()))"
        )
    }

    func testSendBroadcastsSignedRawAndReturnsHash() async throws {
        let vault = try await makeUnlockedVault()
        let sent = Mutex<[JSONValue]>([])
        chainStack.network = { _, body in
            sent.withLock { $0.append(JSONValue(text: String(decoding: body, as: UTF8.self))!) }
            return .init(200, #"{"jsonrpc":"2.0","id":1,"result":"0xwhatever"}"#)
        }
        let service = makeService(vault: vault)

        let fromHDKey = try vault.signingKey(at: .mainUser)
        let quote = TransactionService.Quote(
            from: EthereumAddress(try fromHDKey.ethereumAddress),
            nonce: 0,
            gasPrice: BigUInt(2_000_000_000),
            gasLimit: BigUInt(21_000)
        )
        let hash = try await service.send(
            to: EthereumAddress("0x70997970C51812dc3A010C7d01b50e0d17dc79C8"),
            valueWei: BigUInt("de0b6b3a7640000", radix: 16)!,
            data: Data(),
            quote: quote,
            on: .gnosis
        )

        // The exact bytes change with nonce and key, the shape doesn't.
        XCTAssertEqual(sent.withLock(\.count), 1)
        let body = try XCTUnwrap(sent.withLock(\.first))
        XCTAssertEqual(body["method"], "eth_sendRawTransaction")
        let raw = try XCTUnwrap(body["params"]?.array?.first?.string)
        XCTAssertEqual(hash, raw.web3.hexData?.web3.keccak256.web3.hexString, "its own hash, whatever a server says")
        XCTAssertTrue(raw.hasPrefix("0x"))
        // Double-0x prefix got shipped once — check specifically. A valid
        // signed tx hex never starts with "0x0".
        XCTAssertFalse(raw.hasPrefix("0x0x"))
        // After the prefix, everything must be a hex digit.
        XCTAssertTrue(
            raw.dropFirst(2).allSatisfy(\.isHexDigit),
            "body after 0x must be hex: \(raw.prefix(20))…"
        )
        XCTAssertGreaterThan(raw.count, 150, "signed tx hex should be ≥ ~75 bytes")
    }

    // MARK: - awaitConfirmation

    func testAwaitConfirmationReturnsBlockNumberWhenSeen() async throws {
        chains.answers["eth_getTransactionReceipt"] = [.null, .null, ["blockNumber": "0x7b", "status": "0x1"]]
        let vault = try await makeUnlockedVault()
        let service = makeService(vault: vault)

        let block = try await service.awaitConfirmation(
            hash: "0xaaa",
            on: .gnosis,
            pollInterval: .milliseconds(5),
            timeout: .milliseconds(500)
        )
        XCTAssertEqual(block, 123)
    }

    func testAwaitConfirmationTimesOut() async throws {
        chains.answers["eth_getTransactionReceipt"] = [.null]
        let vault = try await makeUnlockedVault()
        let service = makeService(vault: vault)

        do {
            _ = try await service.awaitConfirmation(
                hash: "0xaaa",
                on: .gnosis,
                pollInterval: .milliseconds(20),
                timeout: .milliseconds(100)
            )
            XCTFail("expected confirmationTimeout")
        } catch TransactionService.Error.confirmationTimeout {
            // expected
        }
    }

    func testAwaitConfirmationRejectsARevertedTransaction() async throws {
        chains.answers["eth_getTransactionReceipt"] = [["blockNumber": "0x7b", "status": "0x0"]]
        let vault = try await makeUnlockedVault()
        let service = makeService(vault: vault)

        do {
            _ = try await service.awaitConfirmation(
                hash: "0xaaa",
                on: .gnosis,
                pollInterval: .milliseconds(5),
                timeout: .milliseconds(500)
            )
            XCTFail("a mined-but-reverted transaction is not a confirmation")
        } catch TransactionService.Error.transactionReverted {
            // expected
        }
    }
}
