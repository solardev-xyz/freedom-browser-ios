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
/// same, so it has to be looked up before the user is offered another.
@MainActor
final class AntSentTransactions {
    struct Sent: Equatable {
        let hash: String
        /// The node's address, as it asked for its count before sending.
        let sender: String?
        let nonce: UInt64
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
    }

    /// How long a mined transaction's number outranks a lower count. The
    /// servers are seconds apart; past this the chain has the say again.
    static let countFloorLifetime: TimeInterval = 120
    static let remembered = 32

    private static let batchCreated = Data("BatchCreated(bytes32,uint256,uint256,address,uint8,uint8,bool)".utf8).web3.keccak256.web3.hexString

    private(set) var sent: [Sent] = []
    private var address: String?
    /// By sender: the number after its last mined transaction.
    private var minedCount: [String: (next: UInt64, at: Date)] = [:]
    private let now: () -> Date

    init(now: @escaping () -> Date = { .now }) {
        self.now = now
    }

    func noteSending(_ transaction: SignedTransactionInspector.Fields) {
        sent.removeAll { $0.hash == transaction.hash }
        sent.append(Sent(
            hash: transaction.hash, sender: address, nonce: transaction.nonce,
            isPurchase: transaction.isStoragePurchase, sentAt: now()
        ))
        sent.removeFirst(max(0, sent.count - Self.remembered))
    }

    /// A server refused it: it isn't out.
    func noteRefused(hash: String) {
        sent.removeAll { $0.hash == hash && $0.succeeded == nil }
    }

    func noteReceipt(_ receipt: Any, for hash: String) {
        guard let receipt = receipt as? [String: Any],
              (receipt["transactionHash"] as? String)?.lowercased() == hash.lowercased(),
              let index = sent.firstIndex(where: { $0.hash == hash.lowercased() }), sent[index].succeeded == nil else { return }
        sent[index].succeeded = receipt["status"] as? String == "0x1"
        sent[index].batchID = Self.createdBatch(receipt)
        guard let sender = sent[index].sender else { return }
        let next = sent[index].nonce + 1
        if next > (minedCount[sender]?.next ?? 0) { minedCount[sender] = (next, now()) }
    }

    /// The batch id in a `createBatch` receipt: the first indexed value of
    /// the postage contract's `BatchCreated`.
    private static func createdBatch(_ receipt: [String: Any]) -> String? {
        for case let entry as [String: Any] in receipt["logs"] as? [Any] ?? [] {
            guard (entry["address"] as? String)?.lowercased() == SwarmStorage.postageStamp.lowercased(),
                  let topics = entry["topics"] as? [String], topics.count > 1,
                  topics[0].lowercased() == batchCreated else { continue }
            return topics[1].lowercased()
        }
        return nil
    }

    /// The count to answer `address` with: what the chain said, or the
    /// number after the last one known to be mined where that is higher.
    func count(_ answered: UInt64, for address: String) -> UInt64 {
        let address = address.lowercased()
        self.address = address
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

    func age(of transaction: Sent) -> TimeInterval { now().timeIntervalSince(transaction.sentAt) }
    func elapsed(since date: Date) -> TimeInterval { now().timeIntervalSince(date) }
}

/// What became of a storage purchase the node reported as failed.
enum StoragePurchaseOutcome: Equatable {
    /// It is on the chain; with the id of the plan it created, if it
    /// created one.
    case bought(batchID: String?)
    /// It may still be mined: another one now could buy twice.
    case open
    /// It wasn't mined and never will be.
    case notBought
}
