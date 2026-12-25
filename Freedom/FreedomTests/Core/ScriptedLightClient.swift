@testable import Freedom
import MyotisKit

@MainActor
final class ScriptedLightClient: LightClient {
    var isReady = true
    var outcome = MyotisCallOutcome.ok(resultHex: "0x", block: 7)
    var asked: [String] = []
    var whileProving: (() async -> Void)?
    /// The light client's JSON for a read.
    var answer: String?
    private(set) var reads: [MyotisRead] = []
    var broadcast = MyotisBroadcastOutcome.notRunning
    private(set) var sent: [String] = []

    func isReady(chainId _: UInt64) -> Bool { isReady }
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome {
        asked.append("\(chainId) \(to) \(data)")
        await whileProving?()
        return outcome
    }

    func read(chainId _: UInt64, _ read: MyotisRead) async -> String? {
        reads.append(read)
        await whileProving?()
        return answer
    }

    func sendRawTransaction(chainId _: UInt64, rawHex: String) async -> MyotisBroadcastOutcome {
        sent.append(rawHex)
        return broadcast
    }
}
