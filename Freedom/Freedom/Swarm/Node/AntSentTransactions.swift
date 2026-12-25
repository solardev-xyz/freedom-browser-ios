import Foundation
import web3

/// What the Swarm node sent since the app started, as `AntChainBridge`
/// saw it go out.
///
/// Two things need it. The node asks for its next transaction number
/// right after its last transaction was mined, and a server that is a
/// block behind still names the number just used: the light client sends
/// such a transaction without a word, and it can never be mined. And a
/// purchase that got no confirmation in time may have been made all the
/// same, so what became of it has to be known before the user is offered
/// another.
@MainActor
final class AntSentTransactions {
    struct Sent: Equatable {
        let hash: String
        /// The node's address, as it asked for its count before sending.
        let sender: String?
        let nonce: UInt64
        /// The signed transaction, to send the very same one again.
        let raw: String
        /// Buys or extends storage (`createBatch`, `topUp`); the others
        /// are the steps before it (swap, approval) and after.
        let isPurchase: Bool
        let sentAt: Date
        /// The receipt's verdict, once one arrived.
        var succeeded: Bool?
        /// The plan a purchase created, from its receipt.
        var batchID: String?
        /// Since when its number is known to be used while no receipt
        /// shows for it.
        var numberUsedSince: Date?
        /// When it last went out, and whether every server asked then
        /// turned it down.
        var lastSent: Date
        var refused = false
    }

    /// How long a mined transaction's number outranks a lower count. The
    /// servers are seconds apart; past this the chain has the say again.
    static let countFloorLifetime: TimeInterval = 120
    static let remembered = 32

    private(set) var sent: [Sent] = []
    private var address: String?
    /// By sender: the number after its last mined transaction.
    private var minedCount: [String: (next: UInt64, at: Date)] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    func noteSending(_ transaction: SignedTransactionInspector.Fields, raw: String) {
        sent.removeAll { $0.hash == transaction.hash }
        sent.append(Sent(
            hash: transaction.hash, sender: address, nonce: transaction.nonce, raw: raw,
            isPurchase: transaction.isStoragePurchase, sentAt: now(), lastSent: now()
        ))
        sent.removeFirst(max(0, sent.count - Self.remembered))
    }

    subscript(hash: String) -> Sent? { sent.first { $0.hash == hash.lowercased() } }

    /// The transaction, if it has had `interval` to be mined and isn't.
    /// It counts as sent again from here on.
    func takeForResending(hash: String, after interval: TimeInterval) -> Sent? {
        guard let index = sent.firstIndex(where: { $0.hash == hash.lowercased() }), sent[index].succeeded == nil,
              elapsed(since: sent[index].lastSent) >= interval else { return nil }
        sent[index].lastSent = now()
        sent[index].refused = false
        return sent[index]
    }

    func noteResent(hash: String, refused: Bool) {
        guard let index = sent.firstIndex(where: { $0.hash == hash }) else { return }
        sent[index].refused = refused
    }

    func noteReceipt(_ receipt: JSONValue?, for hash: String) {
        guard let receipt, receipt["transactionHash"]?.string?.lowercased() == hash.lowercased(),
              let status = receipt["status"]?.string, ["0x0", "0x1"].contains(status),
              let index = sent.firstIndex(where: { $0.hash == hash.lowercased() }), sent[index].succeeded == nil else { return }
        sent[index].succeeded = status == "0x1"
        sent[index].batchID = Self.createdBatch(receipt)
        guard let sender = sent[index].sender else { return }
        let next = sent[index].nonce + 1
        if next > (minedCount[sender]?.next ?? 0) { minedCount[sender] = (next, now()) }
    }

    /// The batch id in a `createBatch` receipt: the first indexed value of
    /// the postage contract's `BatchCreated`.
    private static func createdBatch(_ receipt: JSONValue) -> String? {
        guard case .array(let logs)? = receipt["logs"] else { return nil }
        for log in logs where log["address"]?.string?.lowercased() == PostageContract.address {
            guard case .array(let topics)? = log["topics"], topics.count > 1,
                  topics[0].string?.lowercased() == PostageContract.batchCreated else { continue }
            return topics[1].string?.lowercased()
        }
        return nil
    }

    /// The node asks for its own count only, and right before it sends.
    func noteAsked(for address: String) { self.address = address.lowercased() }

    /// The count to answer `address` with: what the chain said, or the
    /// number after the last one known to be mined where that is higher.
    func count(_ answered: UInt64, for address: String) -> UInt64 {
        let address = address.lowercased()
        guard let mined = minedCount[address], now().timeIntervalSince(mined.at) < Self.countFloorLifetime else { return answered }
        return max(answered, mined.next)
    }

    func noteNumberUsed(hash: String) -> Date? {
        guard let index = sent.firstIndex(where: { $0.hash == hash }) else { return nil }
        let since = sent[index].numberUsedSince ?? now()
        sent[index].numberUsedSince = since
        return since
    }

    /// Whether another transaction that was mined has this one's number.
    func isSuperseded(_ transaction: Sent) -> Bool {
        sent.contains {
            $0.hash != transaction.hash && $0.sender == transaction.sender && $0.nonce == transaction.nonce && $0.succeeded != nil
        }
    }

    func elapsed(since date: Date) -> TimeInterval { now().timeIntervalSince(date) }
}

/// Swarm's postage contract on Gnosis, where the node buys storage.
enum PostageContract {
    static let address = "0x45a1502382541cd610cc9068e88727426b696293"
    static let createBatch = selector("createBatch(address,uint256,uint8,uint8,bytes32,bool)")
    static let topUp = selector("topUp(bytes32,uint256)")
    static let batchCreated = hash("BatchCreated(bytes32,uint256,uint256,address,uint8,uint8,bool)")

    private static func hash(_ signature: String) -> String { Data(signature.utf8).web3.keccak256.web3.hexString }
    /// A function's first four bytes, as hex.
    private static func selector(_ signature: String) -> String { String(hash(signature).dropFirst(2).prefix(8)) }
}

/// What became of a storage purchase the node reported as failed.
enum StoragePurchaseOutcome: Equatable {
    /// It is on the chain; with the id of the plan it created, if it
    /// created one.
    case bought(batchID: String?)
    /// Something the node sent may still be mined: another purchase now
    /// could buy twice.
    case open
    /// Nothing was bought, and nothing it sent can be mined any more.
    case notBought
}
