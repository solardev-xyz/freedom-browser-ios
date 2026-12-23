@testable import Freedom
import MyotisKit

@MainActor
final class ScriptedLightClient: LightClient {
    var isReady = true
    var head: UInt64? = 7
    var outcome = MyotisCallOutcome.ok(resultHex: "0x")
    var asked: [String] = []
    var whileProving: (() async -> Void)?

    func isReady(chainId _: UInt64) -> Bool { isReady }
    func head(chainId _: UInt64) -> UInt64? { head }
    func prove(chainId: UInt64, to: String, data: String) async -> MyotisCallOutcome {
        asked.append("\(chainId) \(to) \(data)")
        await whileProving?()
        return outcome
    }
}
