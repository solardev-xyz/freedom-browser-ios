@testable import Freedom
import MyotisKit

@MainActor
final class ScriptedLightClient: LightClient {
    var isReady = true
    var outcome = MyotisCallOutcome.ok(resultHex: "0x", block: 7)
    var asked: [String] = []
    var whileProving: (() async -> Void)?

    func isReady(chainId _: UInt64) -> Bool { isReady }
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome {
        asked.append("\(chainId) \(to) \(data)")
        await whileProving?()
        return outcome
    }
}
