import BigInt
import Foundation
import SwiftData

/// Who initiated the transaction — desktop's payment-history `KINDS`
/// restricted to what iOS signs today.
enum WalletTransactionKind: String, Codable, CaseIterable {
    /// The wallet's own Send flow.
    case walletSend = "wallet-send"
    /// A dapp's `eth_sendTransaction` through the EIP-1193 bridge.
    case dappSend = "dapp-send"
}

/// Desktop's `STATUSES` for broadcast transactions: born pending, then
/// confirmed or failed once a receipt lands.
enum WalletTransactionStatus: String, Codable, CaseIterable {
    case pending
    case confirmed
    case failed
}

/// Of the app before the engine: only `OldStores` reads it, for the engine to
/// take over. A change of its properties would change the database.
///
/// One outgoing transaction the wallet signed and broadcast — desktop's
/// payment-history row (`src/main/payment-history.js`). Recorded right
/// before the broadcast, finalized when the receipt lands; a row still
/// pending at launch is re-polled once.
///
/// `toAddress` / `amount` / `asset*` describe what the user sees (the
/// ERC-20 recipient and amount for a token transfer, not the contract
/// and the zero value the EVM saw). The asset's symbol and decimals are
/// snapshotted so the row stays readable after a token disappears from
/// the registry.
@Model
final class WalletTransactionRecord {
    @Attribute(.unique) var id: UUID
    var kind: WalletTransactionKind
    var chainID: Int
    var txHash: String
    var fromAddress: String
    var toAddress: String
    /// ERC-20 contract, nil for the chain's native asset.
    var assetAddress: String?
    var assetSymbol: String
    var assetDecimals: Int
    /// Atomic units as a decimal digit string (desktop's schema; SwiftData
    /// has no 256-bit integer).
    var amount: String
    /// Permission key of the dapp that asked, nil for the wallet's own sends.
    var origin: String?
    var status: WalletTransactionStatus
    /// Whether nobody has said yet that it was sent.
    var isUncertain: Bool = false
    var createdAt: Date
    var confirmedAt: Date?
    /// Hex quantities from the receipt.
    var gasUsed: String?
    var gasPrice: String?
    var failureReason: String?

    init(
        id: UUID = UUID(),
        kind: WalletTransactionKind,
        chainID: Int,
        txHash: String,
        fromAddress: String,
        toAddress: String,
        assetAddress: String?,
        assetSymbol: String,
        assetDecimals: Int,
        amount: BigUInt,
        origin: String?,
        createdAt: Date = .now
    ) {
        self.id = id
        self.kind = kind
        self.chainID = chainID
        self.txHash = txHash
        self.fromAddress = fromAddress
        self.toAddress = toAddress
        self.assetAddress = assetAddress
        self.assetSymbol = assetSymbol
        self.assetDecimals = assetDecimals
        self.amount = String(amount)
        self.origin = origin
        self.status = .pending
        self.createdAt = createdAt
    }
}
