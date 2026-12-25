import BigInt
import Foundation
import web3

/// Orchestrates build → sign → broadcast → confirm for a native-token
/// transfer. Pulls nonce from `NonceTracker`, fee from `GasOracle`, signs
/// via Argent's `EthereumAccount`, sends + polls through `WalletRPC`.
///
/// Legacy (pre-EIP-1559) tx shape only in v1 — see `GasOracle.swift` for
/// the rationale.
@MainActor
@Observable
final class TransactionService {
    enum Error: Swift.Error, LocalizedError {
        case recipientInvalid
        case gasEstimateFailed
        case insufficientBalance
        case overtaken
        case signingFailed
        case broadcastMalformed
        case confirmationTimeout
        case transactionReverted

        var errorDescription: String? {
            switch self {
            case .recipientInvalid: return "Recipient isn't a valid Ethereum address."
            case .gasEstimateFailed: return "The network couldn't estimate gas — the transaction may be rejected. Check the recipient and amount."
            case .insufficientBalance: return "Not enough balance to cover the amount plus the network fee."
            case .overtaken: return "Another transaction was sent in the meantime. Go back and start this one again."
            case .signingFailed: return "Couldn't sign the transaction. Unlock the wallet and try again."
            case .broadcastMalformed: return "Signed transaction is malformed — please report this."
            case .confirmationTimeout: return "Transaction hasn't confirmed within the expected window. It may still land — check the explorer."
            case .transactionReverted: return "The transaction was mined but reverted — nothing was transferred. Check the explorer."
            }
        }
    }

    @ObservationIgnored let vault: Vault
    @ObservationIgnored let rpc: WalletRPC
    @ObservationIgnored let nonceTracker: NonceTracker
    @ObservationIgnored let gasOracle: GasOracle
    /// Where broadcasts are recorded (desktop's tx-recorder). Optional so
    /// the service stays constructible without a store in tests.
    @ObservationIgnored var history: WalletTransactionHistoryStore?
    /// What is being sent, by hash.
    @ObservationIgnored private var underWay: [String: Task<SentTransaction, any Swift.Error>] = [:]

    init(vault: Vault, rpc: WalletRPC) {
        self.vault = vault
        self.rpc = rpc
        self.nonceTracker = NonceTracker(rpc: rpc)
        self.gasOracle = GasOracle(chains: rpc.chains)
    }

    /// Translates a logical "send N of token T to recipient" into the
    /// `(to, value, data)` shape the EVM actually broadcasts. Native
    /// passes through; ERC-20 routes through the token contract with
    /// `transfer(recipient, amount)` calldata. Used by both quote
    /// preparation (so estimateGas sees the right params) and the
    /// broadcast itself (so the same params get signed).
    static func buildSend(
        token: Token,
        recipient: EthereumAddress,
        amount: BigUInt
    ) throws -> (to: EthereumAddress, value: BigUInt, data: Data) {
        if let contract = token.address {
            let calldata = try ERC20Coder.encodeTransfer(to: recipient, amount: amount)
            return (contract, 0, calldata)
        }
        return (recipient, amount, Data())
    }

    struct Quote {
        let from: EthereumAddress
        let nonce: Int
        let gasPrice: BigUInt
        let gasLimit: BigUInt
        /// Whether the page chose the nonce. It may mean to replace a
        /// transaction.
        var isNonceGiven = false

        /// Worst-case fee the user pays for this tx. Computed to avoid
        /// drift if callers mutate the underlying gas fields.
        var maxFeeWei: BigUInt { gasPrice * gasLimit }
    }

    /// Fetch nonce + gas price + gas estimate in parallel — independent RPCs,
    /// no reason to serialise. Call once before showing the review screen.
    /// `data` is required (not defaulted) — silent omission for a contract
    /// call would broadcast a value-only tx, the worst class of correctness
    /// bug. Native-send callers pass `Data()` explicitly.
    func prepare(
        from: EthereumAddress,
        to: EthereumAddress,
        valueWei: BigUInt,
        data: Data,
        on chain: Chain
    ) async throws -> Quote {
        async let nonce = nonceTracker.next(for: from.asString(), on: chain)
        async let gasPriceWei = gasOracle.suggestedGasPrice(on: chain)
        async let gasLimitHex = rpc.estimateGas(
            from: from.asString(),
            to: to.asString(),
            valueHex: "0x" + String(valueWei, radix: 16),
            // Data.web3.hexString prefixes; concatenating "0x" yields "0x0x".
            dataHex: data.isEmpty ? "0x" : data.web3.hexString,
            on: chain
        )
        do {
            guard let gasLimit = Hex.bigUInt(try await gasLimitHex) else {
                throw Error.gasEstimateFailed
            }
            return Quote(
                from: from,
                nonce: try await nonce,
                gasPrice: try await gasPriceWei,
                gasLimit: gasLimit
            )
        } catch let failure as ChainFailure where failure.isInsufficientFunds {
            throw Error.insufficientBalance
        }
    }

    /// Quote for a dapp-shaped tx: skip the 3-RPC `prepare` when the
    /// request supplied every override (common for established dapps
    /// that compute their own gas). Partial overrides still go through
    /// prepare and patch the missing slots. Shared by the dapp bridge
    /// and the openlv wallet endpoint.
    func quote(
        for decoded: TransactionParamsCoder.Decoded,
        on chain: Chain
    ) async throws -> Quote {
        if let nonce = decoded.nonce,
           let gasPrice = decoded.gasPriceWei,
           let gasLimit = decoded.gasLimit {
            return Quote(from: decoded.from, nonce: nonce, gasPrice: gasPrice, gasLimit: gasLimit, isNonceGiven: true)
        }
        let estimated = try await prepare(
            from: decoded.from,
            to: decoded.to,
            valueWei: decoded.valueWei,
            data: decoded.data,
            on: chain
        )
        return Quote(
            from: decoded.from,
            nonce: decoded.nonce ?? estimated.nonce,
            gasPrice: decoded.gasPriceWei ?? estimated.gasPrice,
            gasLimit: decoded.gasLimit ?? estimated.gasLimit,
            isNonceGiven: decoded.nonce != nil
        )
    }

    /// Build → sign → broadcast. Caller pre-committed to `quote`. Its nonce
    /// is taken and it is in the history before anyone else has it, so it is
    /// found again even if the app ends meanwhile. One that may have been
    /// sent is kept like one that was, and its receipt is waited for. If it
    /// surely wasn't sent, this throws, and nothing of it is left. The very
    /// same transaction twice at once is sent once, and ends one way for both.
    func send(
        to: EthereumAddress,
        valueWei: BigUInt,
        data: Data,
        quote: Quote,
        on chain: Chain,
        record context: WalletTransactionContext
    ) async throws -> SentTransaction {
        let sender = quote.from.asString()
        guard quote.isNonceGiven || !nonceTracker.isTaken(quote.nonce, for: sender, on: chain) else { throw Error.overtaken }
        let account = try vault.signingAccount()

        let tx = EthereumTransaction(
            from: quote.from,
            to: to,
            value: valueWei,
            data: data,
            nonce: quote.nonce,
            gasPrice: quote.gasPrice,
            gasLimit: quote.gasLimit,
            chainId: chain.id
        )

        let signed: SignedTransaction
        do {
            signed = try account.sign(transaction: tx)
        } catch {
            throw Error.signingFailed
        }
        guard let raw = signed.raw else { throw Error.broadcastMalformed }

        let hash = raw.web3.keccak256.web3.hexString
        if let same = underWay[hash] { return try await same.value }
        try Task.checkCancellation()
        let hasTakenNonce = nonceTracker.take(quote.nonce, for: sender, on: chain)
        let entry = history?.begin(txHash: hash, chainID: chain.id, from: sender, context: context)
        // `raw.web3.hexString` already includes the `0x` prefix;
        // prepending another is how we shipped "0x0x..." as the RPC
        // param and got -32602 back. Don't.
        let sending = Task { [rpc] in try await rpc.chains.send(raw.web3.hexString, chainID: chain.id) }
        underWay[hash] = sending
        defer { underWay[hash] = nil }
        let sent: SentTransaction
        do {
            sent = try await sending.value
        } catch {
            if hasTakenNonce { nonceTracker.giveBack(quote.nonce, for: sender, on: chain) }
            if let entry { history?.end(entry, wasSent: .no) }
            throw error
        }
        if let history, let entry, let row = history.end(entry, wasSent: sent.isCertain ? .yes : .maybe) {
            history.track(row, pollInterval: chain.pollInterval) { [rpc] hash, _ in
                try await rpc.getTransactionReceipt(hash: hash, on: chain)
            }
        }
        return sent
    }

    /// Whether a transaction of this account is being sent, or may be out
    /// though nobody could vouch for it. The next one may then be the same
    /// payment once more, so the user has to decide about it.
    func hasUnresolved(from sender: EthereumAddress, on chain: Chain) -> Bool {
        history?.hasUnresolved(from: sender.asString(), chainID: chain.id) ?? false
    }

    /// Polls for the receipt until it says how the transaction ended, or
    /// the timeout elapses. Returns the confirming block number on success.
    /// Respects `Task.isCancelled` so the caller can bail if the view goes
    /// away. Poll interval defaults to the chain's block time — polling
    /// faster than block production wastes RPCs.
    func awaitConfirmation(
        hash: String,
        on chain: Chain,
        pollInterval: Duration? = nil,
        timeout: Duration = .seconds(180)
    ) async throws -> Int {
        let interval = pollInterval ?? chain.pollInterval
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            // The receipt, not the transaction: a mined transaction
            // has a block number whether it succeeded or reverted. A
            // failed lookup says nothing about it, so the next one counts.
            if let receipt = try? await rpc.getTransactionReceipt(hash: hash, on: chain),
               let hasSucceeded = receipt.hasSucceeded, let block = receipt.blockNumber.flatMap(Hex.int) {
                guard hasSucceeded else { throw Error.transactionReverted }
                return block
            }
            try? await Task.sleep(for: interval)
        }
        throw Error.confirmationTimeout
    }
}
