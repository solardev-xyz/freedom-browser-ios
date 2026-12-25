import BigInt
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
        let service = makeService(vault: vault)
        let sent = try await send(service, nonce: 0)

        // The exact bytes change with nonce and key, the shape doesn't.
        XCTAssertEqual(chains.sent.count, 1)
        let raw = try XCTUnwrap(chains.sent.first)
        XCTAssertEqual(sent.hash, raw.web3.hexData?.web3.keccak256.web3.hexString)
        XCTAssertTrue(sent.isCertain)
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

    private let sender = "0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266"

    private func send(_ service: TransactionService, nonce: Int, isNonceGiven: Bool = false) async throws -> SentTransaction {
        try await service.send(
            to: EthereumAddress("0x70997970C51812dc3A010C7d01b50e0d17dc79C8"),
            valueWei: BigUInt("de0b6b3a7640000", radix: 16)!,
            data: Data(),
            quote: TransactionService.Quote(
                from: EthereumAddress(sender), nonce: nonce, gasPrice: BigUInt(2_000_000_000), gasLimit: BigUInt(21_000),
                isNonceGiven: isNonceGiven
            ),
            on: .gnosis,
            record: WalletTransactionContext(
                kind: .walletSend, toAddress: "0x70997970c51812dc3a010c7d01b50e0d17dc79c8", assetAddress: nil, assetSymbol: "xDAI",
                assetDecimals: 18, amount: BigUInt("de0b6b3a7640000", radix: 16)!
            )
        )
    }

    /// A payment that may be on its way isn't a failure: the next one must
    /// not take its place, and the user has to find it.
    func testATransactionThatMayBeOutIsKept() async throws {
        let service = makeService(vault: try await makeUnlockedVault())
        let container = try inMemoryContainer(for: WalletTransactionRecord.self)
        let history = WalletTransactionHistoryStore(context: container.mainContext)
        service.history = history
        chains.answers = ["eth_getTransactionCount": ["0x7"], "eth_getTransactionReceipt": [.null]]
        chains.sending = .success(false)
        _ = try await service.nonceTracker.next(for: sender, on: .gnosis)
        let sent = try await send(service, nonce: 7)
        XCTAssertFalse(sent.isCertain)
        XCTAssertEqual(history.entries.map(\.txHash), [sent.hash])
        XCTAssertEqual(history.entries.first?.status, .pending)
        XCTAssertTrue(service.hasUnresolved(from: EthereumAddress(sender), on: .gnosis))
        var next = try await service.nonceTracker.next(for: sender, on: .gnosis)
        XCTAssertEqual(next, 8)
        // Prepared before that one was sent, it would take its place.
        do {
            let sent = try await send(service, nonce: 7)
            XCTFail("\(sent)")
        } catch TransactionService.Error.overtaken {}

        // One that surely wasn't sent leaves nothing behind.
        chains.sending = .failure(ChainFailure(message: "nonce too low", code: -32000))
        do {
            let sent = try await send(service, nonce: 8)
            XCTFail("\(sent)")
        } catch { XCTAssertEqual((error as? ChainFailure)?.message, "nonce too low") }
        XCTAssertEqual(history.entries.count, 1)
        next = try await service.nonceTracker.next(for: sender, on: .gnosis)
        XCTAssertEqual(next, 8, "the one before it may still be out")
        history.clearAll()
    }

    /// A page may send the same one twice at once. It is one payment, so it
    /// is sent once and ends one way.
    func testTheSameTransactionTwiceAtOnce() async throws {
        let service = makeService(vault: try await makeUnlockedVault())
        let container = try inMemoryContainer(for: WalletTransactionRecord.self)
        let history = WalletTransactionHistoryStore(context: container.mainContext)
        service.history = history
        chains.answers = ["eth_getTransactionCount": ["0x7"], "eth_getTransactionReceipt": [.null]]
        chains.whenSending = { try? await Task.sleep(for: .milliseconds(100)) }
        for (sending, rows) in [
            (Result<Bool, ChainFailure>.failure(ChainFailure(message: "nonce too low", code: -32000)), 0), (.success(false), 1),
        ] {
            chains.sending = sending
            let count = chains.sent.count
            async let first = send(service, nonce: 7, isNonceGiven: true)
            async let second = send(service, nonce: 7, isNonceGiven: true)
            let ends = [try? await first, try? await second]
            XCTAssertEqual(ends[0]?.hash, ends[1]?.hash)
            XCTAssertEqual(ends[0] == nil, rows == 0)
            XCTAssertEqual(chains.sent.count, count + 1)
            XCTAssertEqual(history.entries.count, rows)
            let next = try await service.nonceTracker.next(for: sender, on: .gnosis)
            XCTAssertEqual(next, 7 + rows)
        }
        // Later it is sent once more, and a refusal doesn't undo the first.
        chains.sending = .failure(ChainFailure(message: "nonce too low", code: -32000))
        let again = try? await send(service, nonce: 7, isNonceGiven: true)
        XCTAssertNil(again)
        XCTAssertTrue(service.hasUnresolved(from: EthereumAddress(sender), on: .gnosis))
        let next = try await service.nonceTracker.next(for: sender, on: .gnosis)
        XCTAssertEqual(next, 8)
        history.clearAll()
    }

    /// While it is on its way, its nonce is taken and it can be found.
    func testATransactionOnItsWay() async throws {
        let service = makeService(vault: try await makeUnlockedVault())
        let container = try inMemoryContainer(for: WalletTransactionRecord.self)
        let history = WalletTransactionHistoryStore(context: container.mainContext)
        service.history = history
        chains.answers = ["eth_getTransactionCount": ["0x7"], "eth_getTransactionReceipt": [.null]]
        let nonce = try await service.nonceTracker.next(for: sender, on: .gnosis)
        var seen: [String] = []
        var next: Int?
        var isUnresolved = false
        chains.whenSending = { [sender] in
            seen = history.entries.map(\.txHash)
            next = try? await service.nonceTracker.next(for: sender, on: .gnosis)
            isUnresolved = service.hasUnresolved(from: EthereumAddress(sender), on: .gnosis)
        }
        let sent = try await send(service, nonce: nonce)
        XCTAssertEqual(seen, [sent.hash])
        XCTAssertEqual(next, 8)
        XCTAssertTrue(isUnresolved)
        XCTAssertFalse(service.hasUnresolved(from: EthereumAddress(sender), on: .gnosis))
        history.clearAll()
    }

    func testANonceTheChainDoesNotGive() async throws {
        let service = makeService(vault: try await makeUnlockedVault())
        for answer: JSONValue in ["0x", "", "0xzz", "-0x1", .null] {
            chains.answers["eth_getTransactionCount"] = [answer]
            do {
                let nonce = try await service.nonceTracker.next(for: sender, on: .gnosis)
                XCTFail("\(answer) is \(nonce)")
            } catch { XCTAssertEqual(error as? ChainFailure, .unreadable) }
        }
    }

    // MARK: - awaitConfirmation

    func testAwaitConfirmationReturnsBlockNumberWhenSeen() async throws {
        // A block alone doesn't say how it ended.
        chains.answers["eth_getTransactionReceipt"] = [
            .null, ["transactionHash": "0xaaa", "blockNumber": "0x7b"], ["transactionHash": "0xaaa", "status": "0x1"], "odd",
            ["transactionHash": "0xbbb", "blockNumber": "0x7a", "status": "0x0"],
            ["transactionHash": "0xaaa", "blockNumber": "0x7b", "status": "0x1"],
        ]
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
        chains.answers["eth_getTransactionReceipt"] = [
            ["transactionHash": "0xaaa", "blockNumber": "0x7b", "status": "0x0"],
        ]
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
