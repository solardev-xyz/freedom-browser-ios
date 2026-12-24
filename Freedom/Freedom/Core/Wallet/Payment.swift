import BigInt
import Foundation

/// What a transaction pays for each unit of gas.
nonisolated enum GasFees: Codable, Equatable, Sendable {
    case legacy(price: BigUInt)
    /// The most it pays, and what of that goes to whoever builds the block.
    case dynamic(maximum: BigUInt, tip: BigUInt)

    var maximum: BigUInt {
        switch self {
        case .legacy(let price): price
        case .dynamic(let maximum, _): maximum
        }
    }

    private enum Keys: CodingKey { case gas_price, max_fee_per_gas, max_priority_fee_per_gas }

    init(from decoder: Decoder) throws {
        let fees = try decoder.container(keyedBy: Keys.self)
        func amount(_ key: Keys) throws -> BigUInt {
            guard let amount = BigUInt(try fees.decode(String.self, forKey: key)) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: fees, debugDescription: "no amount")
            }
            return amount
        }
        self = fees.contains(.gas_price)
            ? .legacy(price: try amount(.gas_price))
            : .dynamic(maximum: try amount(.max_fee_per_gas), tip: try amount(.max_priority_fee_per_gas))
    }

    func encode(to encoder: Encoder) throws {
        var fees = encoder.container(keyedBy: Keys.self)
        switch self {
        case .legacy(let price): try fees.encode(String(price), forKey: .gas_price)
        case .dynamic(let maximum, let tip):
            try fees.encode(String(maximum), forKey: .max_fee_per_gas)
            try fees.encode(String(tip), forKey: .max_priority_fee_per_gas)
        }
    }
}

/// A payment of the user's own before they agreed to it: all of it but the
/// nonce, which the engine picks as it signs.
nonisolated struct PaymentDraft: Equatable, Sendable {
    let account: WalletAccount
    /// What the user is shown and agrees to. The rest is made of it.
    let recipient: String
    let amount: BigUInt
    let chainID: Int
    let to: String
    let value: BigUInt
    let data: Data
    let gasLimit: BigUInt
    let fees: GasFees
    let token: Token

    /// The most the network takes for it.
    var maxFee: BigUInt { gasLimit * fees.maximum }
}

/// How a payment's fee compares with what is usual now (freedom-core's
/// design 0005, Plausibility).
nonisolated struct FeeVerdict: Decodable, Equatable, Sendable {
    /// False where nothing says what is usual.
    let comparable: Bool
    /// How many times as much it is: "1.2".
    let ratio: String?
    /// It is so much more that the user has to agree to it by itself.
    let above: Bool
    /// One server said what is usual.
    let one_endpoint: Bool
}

/// A payment that was handed over.
nonisolated struct SentPayment: Decodable, Equatable, Sendable {
    /// `uncertain`: nobody can say whether it got anywhere.
    private let outcome: String
    let hash: String
    let intent_id: String
    /// Its row in the history.
    let payment_id: Int?

    var isCertain: Bool { outcome == "sent" }
}

/// Why a payment didn't go out.
nonisolated struct PaymentFailure: LocalizedError, Equatable {
    enum Reason: String, Decodable, Sendable {
        case insufficient_funds, nonce, fees, gas, provider, too_large, storage, full, other
    }

    let reason: Reason
    /// The network was asked and refused it. Otherwise nothing left the
    /// phone.
    let wasRefused: Bool
    /// A try before this one may be out, so it is no loss, and another
    /// payment in its place could pay twice.
    let mayBeOut: Bool
    /// It is kept among the payments that wait.
    let isKept: Bool

    var errorDescription: String? {
        if mayBeOut {
            return "It was sent before, and may still go through. Check the explorer before you send another one."
        }
        let why = switch reason {
        case .insufficient_funds: "There isn't enough in the account for the amount and the network fee."
        case .nonce: "The account has sent another payment in the meantime."
        case .fees: "The network fee is too low for the network now."
        case .gas: "It would need more gas than it may use."
        case .provider: "No server could be reached."
        case .too_large: "It is too large for the network."
        case .storage: "It couldn't be saved on this phone."
        case .full: "Too many payments still wait to be confirmed."
        case .other: wasRefused ? "The network refused it." : "Something went wrong."
        }
        return wasRefused ? why : why + " Nothing left this phone."
    }
}

/// The engine ended before it said how a payment went. The next one finds it
/// if it was signed.
nonisolated struct PaymentLost: LocalizedError {
    var errorDescription: String? {
        "The wallet stopped before it could say whether this was sent. Look it up under Activity before you send it again."
    }
}

/// A payment that was signed and isn't final yet. The engine says where it
/// stands and what may be done with it.
nonisolated struct WaitingPayment: Decodable, Identifiable, Equatable, Sendable {
    enum Standing: String, Decodable, Sendable {
        case sending, sent, uncertain, refused, absent, pending
        case notSent = "not-sent"
    }

    enum Step: String, Decodable, Sendable { case again, replace, discard, close }

    /// Nothing could say for a day how it ended.
    struct Unconfirmed: Decodable, Equatable, Sendable {
        let since_ms: Int
        /// Its place in the queue is used, so it can't go through any more.
        let block: Int?
    }

    let intent_id: String
    let chain_id: Int
    let sender: String?
    let account: Int?
    let nonce: Int
    let hash: String
    let kind: PaymentKind
    let origin: String?
    /// A token's contract. Nil for the network's own coin.
    let asset: String?
    let to: String?
    let amount: String?
    let created_at_ms: Int?
    let attention: Standing
    let mined: Bool
    let may: [Step]
    /// A later payment of the account waits behind it.
    let gap: Bool
    let couldnt_confirm: Unconfirmed?

    var id: String { intent_id }

    /// It may go through though nobody saw it go out.
    var mayBeOut: Bool { !mined && [.uncertain, .absent, .pending].contains(attention) }
}

nonisolated enum PaymentKind: String, Decodable, Sendable {
    case wallet = "wallet-send"
    /// A site asked for it.
    case site = "dapp-send"
    /// Desktop's others.
    case other

    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }
}

/// A payment in the history.
nonisolated struct PaymentRecord: Decodable, Identifiable, Equatable, Sendable {
    enum Status: String, Decodable, Sendable {
        case pending, confirmed, failed
        /// Another payment of the account took its place.
        case taken, dropped
        /// The user closed it, and nothing says how it ended.
        case unconfirmed
    }

    struct Notes: Decodable, Equatable, Sendable {
        let intentId: String?
        let symbol: String?
        let decimals: Int?
        let failureReason: String?
    }

    let id: Int
    let kind: PaymentKind
    let chainId: Int
    let txHash: String?
    let fromAddress: String?
    let toAddress: String?
    /// A token's contract. Nil for the network's own coin.
    let asset: String?
    let amount: String?
    let origin: String?
    let status: Status
    let createdAt: Double
    let confirmedAt: Double?
    let gasUsed: String?
    let gasPrice: String?
    let metadata: Notes?

    var created: Date { Date(timeIntervalSince1970: createdAt / 1000) }
    var confirmed: Date? { confirmedAt.map { Date(timeIntervalSince1970: $0 / 1000) } }
}
