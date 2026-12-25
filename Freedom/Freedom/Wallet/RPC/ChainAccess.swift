import BigInt
import Foundation

/// A chain, whoever answers for it.
@MainActor
protocol ChainAccess: AnyObject {
    func read(_ ask: ChainAsk) async throws -> ChainAnswer
    /// What a transaction pays for gas now.
    func fees(chainID: Int) async throws -> ChainFees
    /// The web page a contract holds.
    func document(of app: OnchainAppRef) async throws -> ChainDocument
    /// Sends a signed transaction. Throws a `ChainFailure` if it surely
    /// wasn't sent, and is only cancelled before it has begun: then what
    /// became of it has to be known.
    func send(_ transaction: String, chainID: Int) async throws -> SentTransaction
    /// Sends one that isn't mined once more, as it is: it can only be
    /// mined once. Through the public servers, since those say when they
    /// turn one down; where the chain's settings let none of them send,
    /// the way it went before.
    func sendAgain(_ transaction: String, chainID: Int) async throws -> SentTransaction
}

/// A transaction that has left the app.
nonisolated struct SentTransaction: Equatable, Sendable {
    let hash: String
    /// False when nobody can say whether it got anywhere. It may still go
    /// through, so another one in its place could pay a second time.
    let isCertain: Bool
}

/// One JSON-RPC read.
nonisolated struct ChainAsk: Equatable, Sendable {
    let chainID: Int
    let method: String
    var params: [JSONValue] = []
    /// The permission key of the page that asks. A page waits for its
    /// answer, so a slow source gives way sooner to the next.
    var page: String?
    /// Swarm's own reads, which queue behind everything else.
    var isBackground = false
    /// A search for Swarm's transactions in the logs. Not every source can
    /// tell that none is missing, so it has its own.
    var isSwarmLogScan = false
    /// Sources that mustn't answer it.
    var excluded: [ChainSource] = []
}

nonisolated struct ChainAnswer: Sendable {
    /// The result as its source wrote it.
    let json: Data
    let source: ChainSource
    /// A proof covers it, or enough servers agree on it.
    let isVerified: Bool

    var isNull: Bool { json == Data("null".utf8) }

    func value<Value: Decodable>(as _: Value.Type = Value.self) throws -> Value {
        guard let value = try? JSONDecoder().decode(Value.self, from: json) else { throw ChainFailure.unreadable }
        return value
    }
}

nonisolated struct ChainFees: Equatable, Sendable {
    /// What a transaction in the next block should pay for each unit of gas.
    let gasPrice: BigUInt
    /// What each unit of gas costs in the latest block. Nil on a chain
    /// without a base fee.
    let baseFee: BigUInt?
}

/// A contract's page, and who vouches for it.
nonisolated struct ChainDocument: Sendable {
    enum Standing: String, Decodable, Sendable {
        /// Proven, agreed on, or from the user's own server.
        case trusted
        /// One public server's word.
        case untrusted
        /// The servers contradict each other.
        case conflict
    }

    let html: String
    let hash: String
    let standing: Standing
    let trust: ENSTrust
}

/// Why there is no answer from a chain.
nonisolated struct ChainFailure: LocalizedError, Equatable {
    /// What a node said, or what freedom-core tried. It names no server.
    let message: String
    /// The JSON-RPC code of an answer that is an error: 3 for a contract
    /// that refused.
    var code: Int?
    /// What the contract gave as its reason, for instance.
    var data: JSONValue?
    var isTimeout = false
    /// Everyone who was asked judged the transaction and turned it down.
    /// The message is the last one's.
    var wasRefused = false
    /// The page a contract holds is too large.
    var isTooLarge = false
    /// The contract answered with something that isn't a page.
    var isNoPage = false

    static let unreadable = ChainFailure(message: "The answer can't be read")
    static let unsettled = ChainFailure(message: "The chain's settings kept changing")

    /// The account can't pay for the transaction.
    var isInsufficientFunds: Bool { message.localizedCaseInsensitiveContains("insufficient funds") }

    var errorDescription: String? {
        if code != nil { return message }
        return isTimeout
            ? "The network took too long to answer. Try again."
            : "The network couldn't answer. Check your connection and try again."
    }
}
