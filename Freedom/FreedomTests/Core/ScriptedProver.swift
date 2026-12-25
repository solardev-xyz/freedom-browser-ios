@testable import Freedom
import Foundation

@MainActor
final class ScriptedProver: StateProver {
    var outcome: Result<Data, any Error> = .failure(URLError(.cannotConnectToHost))
    private(set) var asked: [String] = []

    func prove(chainID: Int, method: String, params: String) async throws -> Data {
        asked.append("\(chainID) \(method) \(params)")
        return try outcome.get()
    }
}
