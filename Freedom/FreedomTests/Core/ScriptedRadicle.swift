@testable import Freedom
import Foundation
import RadicleKit

/// A Radicle node that writes down what it is asked, and has it answered as
/// the test wants.
@MainActor
final class ScriptedRadicle: RadicleActions, RadicleFetches {
    static let repository = "rad:z3gqcJUoA1n9HaHKufZs5FCSGazv5"

    var status = RadicleStatus.running
    var whyNot: String?
    var whyNoRoom: String?
    var seeded = [ScriptedRadicle.repository]
    /// What the next calls answer, whatever they are.
    var failure: String?
    private(set) var asked: [String] = []

    nonisolated deinit {}

    func forget() { asked = [] }

    private func answer(_ asked: String, _ json: String) -> String {
        self.asked.append(asked)
        return failure.map { #"{"error":"\#($0)"}"# } ?? json
    }

    func statusJSON() async -> String { #"{"connectedPeers":3,"home":"/var/mobile"}"# }
    func identityJSON() async -> String { answer("identity", #"{"did":"did:key:z6Mk","nid":"z6Mk","alias":"phone"}"#) }

    func listSeededReposJSON() async -> String {
        answer("list", "[" + seeded.map { #"{"rid":"\#($0)"}"# }.joined(separator: ",") + "]")
    }

    func unseedRepoJSON(rid: String) async -> String { answer("unseed \(rid)", #"{"ok":true}"#) }

    func createIssueJSON(rid: String, title: String, description: String, labels: [String]) async -> String {
        answer("issue \(rid) \(title)|\(description)|\(labels.joined(separator: ","))", #"{"id":"a1b2c3"}"#)
    }

    func commentIssueJSON(rid: String, issueId: String, body: String, replyTo: String?) async -> String {
        answer("comment \(rid) \(issueId)|\(body)|\(replyTo ?? "-")", #"{"id":"d4e5f6"}"#)
    }

    func editIssueStateJSON(rid: String, issueId: String, state: String) async -> String {
        answer("state \(rid) \(issueId)|\(state)", #"{"id":"0a0b0c"}"#)
    }

    func commentPatchJSON(rid: String, revisionId: String, body: String) async -> String {
        answer("patch \(rid) \(revisionId)|\(body)", #"{"id":"0d0e0f"}"#)
    }

    // MARK: - Fetches

    func status(rid: String) async -> [String: Any] {
        ["rid": rid, "state": "failed", "lastError": "could not read /var/mobile/x", "progress": NSNull()]
    }

    func startFetch(rid: String) async -> [String: Any] {
        asked.append("fetch \(rid)")
        return ["rid": rid, "state": "fetching", "progress": ["phase": "starting"], "lastError": NSNull()]
    }

    func cancelFetch(rid: String) async { asked.append("cancel \(rid)") }
}
