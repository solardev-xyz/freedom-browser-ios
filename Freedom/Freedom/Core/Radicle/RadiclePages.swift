import CoreKit
import Foundation
import OSLog
import RadicleKit

private let log = Logger(subsystem: "com.browser.Freedom", category: "RadiclePages")

/// What the Radicle node does for pages. Each answers with JSON, which has an
/// `error` if it failed.
@MainActor
protocol RadicleActions: AnyObject {
    var status: RadicleStatus { get }
    func statusJSON() async -> String
    func identityJSON() async -> String
    func listSeededReposJSON() async -> String
    func unseedRepoJSON(rid: String) async -> String
    func createIssueJSON(rid: String, title: String, description: String, labels: [String]) async -> String
    func commentIssueJSON(rid: String, issueId: String, body: String, replyTo: String?) async -> String
    func editIssueStateJSON(rid: String, issueId: String, state: String) async -> String
    func commentPatchJSON(rid: String, revisionId: String, body: String) async -> String
}

extension RadicleNode: RadicleActions {}

/// Fetches repositories in the background and knows how far each is.
@MainActor
protocol RadicleFetches: AnyObject {
    func status(rid: String) async -> [String: Any]
    func startFetch(rid: String) async -> [String: Any]
    func cancelFetch(rid: String) async
}

extension RadicleSeedTracker: RadicleFetches {}

/// What a site wants of the user's Radicle node.
nonisolated enum RadicleQuestion: Equatable, Sendable {
    case connect
    case seed(String)
    case unseed(String)
    /// To know who the user is there, and to ask to write as them.
    case identity
    /// `isRationed`: it may write without asking, but has done so as often
    /// as it may for now.
    case write(RadicleWrite, isRationed: Bool)
}

/// Serves `window.radicle`. The node does what a page asks for, the engine
/// holds what a site may (freedom-core's design 0012), and this asks the user
/// for the rest. Methods, questions and refusals are the desktop's
/// (`page-radicle.js`), as its dispatcher isn't in the engine yet.
@MainActor
final class RadiclePages {
    private struct Asked {
        let method: String
        let params: JSONValue
        let document: PageDocument
        weak var host: (any PageHost)?
    }

    private let pages: CorePages
    private let sites: RadicleSites
    private let node: any RadicleActions
    private let fetches: any RadicleFetches
    /// Why the node does nothing for a page now, or nil if it does:
    /// `integration-disabled`, `node-stopped` or `node-not-ready`.
    private let whyNot: () -> String?
    /// Why there is no room for another repository, or nil if there is.
    private let whyNoRoom: (String) async -> String?
    /// The sites that want to hear how fetches go: those that have asked.
    private var following: Set<String> = []

    init(
        pages: CorePages, sites: RadicleSites, node: any RadicleActions, fetches: any RadicleFetches,
        whyNot: @escaping () -> String?, whyNoRoom: @escaping (String) async -> String?
    ) {
        (self.pages, self.sites, self.node, self.fetches) = (pages, sites, node, fetches)
        (self.whyNot, self.whyNoRoom) = (whyNot, whyNoRoom)
    }

    // MARK: - A page's request

    func request(_ method: String, _ params: JSONValue, from host: any PageHost) async -> PageAnswer {
        guard let document = host.document, !document.key.isEmpty else { return .error(.noAddress) }
        pages.see(host, document)
        do {
            return .result(try await serve(Asked(method: method, params: params, document: document, host: host)))
        } catch let refusal as PageRefusal {
            return .error(refusal)
        } catch let error as CoreError where error.code == "old_app_pending" {
            return .error(.failed("Open your wallet in the app once, then try again"))
        } catch {
            log.error("\(method, privacy: .public): \(String(describing: error), privacy: .private)")
            return .error(.init(4900, "Radicle permissions are not available", reason: "grants_unavailable"))
        }
    }

    private func serve(_ ask: Asked) async throws -> JSONValue {
        if whyNot() == "integration-disabled" {
            throw PageRefusal(4900, "Radicle integration is disabled", reason: "integration-disabled")
        }
        switch ask.method {
        case "radicle_requestAccess": return try await connect(ask)
        case "radicle_getCapabilities": return abilities(isConnected: try await site(of: ask) != nil)
        case "radicle_getNodeStatus": return try await status(try await connected(ask), ask)
        case "radicle_disconnect":
            _ = try await connected(ask)
            following.remove(ask.document.key)
            try await sites.disconnect(ask.document.key)
            return ["connected": false]
        case "radicle_listSeededRepos":
            _ = try await working(ask)
            return try Self.read(await node.listSeededReposJSON(), else: "the read failed")
        case "radicle_getSeedStatus":
            let id = try repository(of: ask)
            _ = try await working(ask)
            following.insert(ask.document.key)
            return Self.told(await fetches.status(rid: id))
        case "radicle_sync": return try await sync(ask)
        case "radicle_seed": return try await seed(ask)
        case "radicle_unseed": return try await unseed(ask)
        case "radicle_getIdentity":
            try await mayWrite(ask)
            return try Self.read(await node.identityJSON(), else: "the read failed")
        default:
            guard let write = try RadicleWrite(ask.method, ask.params) else {
                throw PageRefusal(4200, "Unknown method" + (ask.method.utf8.count > 128 ? "" : ": \(ask.method)"))
            }
            return try await self.write(write, ask)
        }
    }

    // MARK: - Whether it may

    private func site(of ask: Asked) async throws -> RadicleSite? { try await sites.site(ask.document.key) }

    /// Before anything is done for the page: the user, or a wait, may have
    /// taken long enough for it to be gone, or disconnected.
    @discardableResult
    private func connected(_ ask: Asked) async throws -> RadicleSite {
        let site = try await site(of: ask)
        guard ask.host?.document == ask.document else { throw PageRefusal.noAddress }
        guard let site else { throw PageRefusal.notConnected(to: "radicle") }
        return site
    }

    /// The same for what only a node that runs can do.
    @discardableResult
    private func working(_ ask: Asked) async throws -> RadicleSite {
        let site = try await connected(ask)
        if let reason = whyNot() { throw PageRefusal(4900, "Radicle node is not running", reason: reason) }
        Task { [sites] in try? await sites.touch(ask.document) }
        return site
    }

    private func agree(_ question: RadicleQuestion, _ ask: Asked) async throws -> JSONValue {
        guard let host = ask.host else { throw PageRefusal.noAddress }
        let decision = await pages.ask(.radicle(question), by: host, for: ask.document) {}
        guard case .approved(let choices) = decision else { throw PageRefusal.rejected }
        return choices
    }

    // MARK: - Connecting

    private func connect(_ ask: Asked) async throws -> JSONValue {
        if try await site(of: ask) == nil {
            _ = try await agree(.connect, ask)
            // Another of the site's pages may have been faster.
            if try await site(of: ask) == nil {
                try await sites.give(.connection, to: ask.document)
                // The page has its answer first.
                Task { pages.tell(ask.document.key, .radicle("connect", ["origin": .string(ask.document.key)])) }
            }
        } else {
            try await sites.touch(ask.document)
        }
        return [
            "connected": true, "origin": .string(ask.document.key), "capabilities": abilities(isConnected: true),
        ]
    }

    private func abilities(isConnected: Bool) -> JSONValue {
        let reason = whyNot() ?? (isConnected ? nil : "not-connected")
        return [
            "specVersion": "0.2", "canUseNode": .bool(reason == nil), "reason": reason.map(JSONValue.string) ?? .null,
            "writes": ["issue", "issueComment", "issueState", "patchComment"],
        ]
    }

    private func status(_ site: RadicleSite, _ ask: Asked) async throws -> JSONValue {
        try await sites.touch(ask.document)
        let isRunning = whyNot() == nil
        var status: [String: JSONValue] = ["running": .bool(isRunning), "status": .string(node.status.rawValue)]
        if isRunning {
            status["peers"] = JSONValue.object(of: await node.statusJSON())["connectedPeers"]
            let identity = JSONValue.object(of: await node.identityJSON())
            // The whole network knows the name. The number is this very
            // node's, and only for a site that may know who the user is.
            status["alias"] = identity["alias"]
            if site.mayAskToWrite { status["nid"] = identity["nid"] }
        }
        return .object(status)
    }

    // MARK: - Repositories

    private func repository(of ask: Asked) throws -> String {
        guard let id = RadicleID.repository(ask.params["rid"]?.string) else { throw PageRefusal.noRepository }
        return id
    }

    private func seed(_ ask: Asked) async throws -> JSONValue {
        let id = try repository(of: ask)
        try await working(ask)
        // Nobody is asked about what can't be done.
        if let refusal = await whyNoRoom(id) { throw PageRefusal(4900, refusal, reason: "storage-full") }
        _ = try await agree(.seed(id), ask)
        try await working(ask)
        following.insert(ask.document.key)
        return ["rid": .string(id), "seeded": true, "status": Self.told(await fetches.startFetch(rid: id))]
    }

    private func unseed(_ ask: Asked) async throws -> JSONValue {
        let id = try repository(of: ask)
        try await working(ask)
        _ = try await agree(.unseed(id), ask)
        try await working(ask)
        await fetches.cancelFetch(rid: id)
        _ = try Self.read(await node.unseedRepoJSON(rid: id), else: "the write failed")
        return ["rid": .string(id), "seeded": false]
    }

    /// Fetches again what the user already seeds. A fetch would seed any
    /// other, and that is theirs to say.
    private func sync(_ ask: Asked) async throws -> JSONValue {
        let id = try repository(of: ask)
        try await working(ask)
        let seeded = try Self.read(await node.listSeededReposJSON(), else: "the read failed")
        guard case .array(let all) = seeded, all.contains(where: { $0["rid"]?.string == id }) else {
            throw PageRefusal(-32602, "Repository is not seeded", reason: "not_seeded")
        }
        try await working(ask)
        following.insert(ask.document.key)
        return ["rid": .string(id), "status": Self.told(await fetches.startFetch(rid: id))]
    }

    /// How a fetch goes, for the pages of the sites that follow.
    func fetching(_ status: [String: Any]) {
        let told = Self.told(status)
        for key in following where sites.all.contains(where: { $0.origin == key }) {
            pages.tell(key, .radicle("seedStatus", told))
        }
    }

    // MARK: - As the user

    /// It may know who the user is, and ask to write as them.
    private func mayWrite(_ ask: Asked) async throws {
        guard try await !working(ask).mayAskToWrite else { return }
        _ = try await agree(.identity, ask)
        guard try await !working(ask).mayAskToWrite else { return }
        try await sites.give(.writing, to: ask.document)
    }

    private func write(_ write: RadicleWrite, _ ask: Asked) async throws -> JSONValue {
        try await mayWrite(ask)
        let isRationed = try await working(ask).writesAlways
        // It counts, so it is asked last.
        if isRationed, try await sites.mayWrite(ask.document) {
            try await working(ask)
            return try await publish(write)
        }
        let choices = try await agree(.write(write, isRationed: isRationed), ask)
        guard let outcome = choices["outcome"]?.string.flatMap(RadicleWrite.Outcome.init) else {
            throw PageRefusal.rejected
        }
        if outcome != .always, isRationed { try await sites.stopWritingAlways(ask.document.key) }
        if outcome == .stop { throw PageRefusal.rejected }
        if outcome == .always { try await sites.give(.writingAlways, to: ask.document) }
        guard try await working(ask).mayAskToWrite else {
            throw PageRefusal(4100, "Origin lacks the signing grant", reason: "signing_not_granted")
        }
        return try await publish(write)
    }

    private func publish(_ write: RadicleWrite) async throws -> JSONValue {
        let id = write.repository
        let answer = switch write.change {
        case .issue(let title, let description, let labels):
            await node.createIssueJSON(rid: id, title: title, description: description, labels: labels)
        case .comment(let issue, let body, let replyTo):
            await node.commentIssueJSON(rid: id, issueId: issue, body: body, replyTo: replyTo)
        case .state(let issue, let state):
            await node.editIssueStateJSON(rid: id, issueId: issue, state: state.rawValue)
        case .patchComment(let patch, let revision, let body):
            await node.commentPatchJSON(rid: id, revisionId: revision ?? patch, body: body)
        }
        let written = try Self.read(answer, else: "the write failed")
        guard written["id"] != nil else { throw PageRefusal(-32603, "the write failed", reason: "native_failed") }
        return written
    }

    // MARK: - The node's answers

    /// What it says of an error may name folders of this phone, so a page
    /// hears only what kind of error it is.
    private static func read(_ json: String, else failure: String) throws -> JSONValue {
        guard let value = JSONValue(ofPage: json) else { throw PageRefusal(-32603, failure, reason: "native_failed") }
        guard let error = value["error"]?.string else { return value }
        log.error("the node: \(error, privacy: .private)")
        let isAbsent = error.localizedCaseInsensitiveContains("not found")
        let reason = error.localizedCaseInsensitiveContains("announce refs failed") ? "announce_failed"
            : isAbsent ? "repo_not_found" : "native_failed"
        throw PageRefusal(-32603, words(for: error, else: failure), reason: reason)
    }

    private static func words(for error: String, else failure: String) -> String {
        if error.localizedCaseInsensitiveContains("not found") { return "not found" }
        return error.localizedCaseInsensitiveContains("cancel") ? "request cancelled" : failure
    }

    private static func told(_ status: [String: Any]) -> JSONValue {
        func plain(_ holder: [String: Any], _ name: String) -> [String: Any] {
            guard let error = holder[name] as? String else { return holder }
            return holder.merging([name: words(for: error, else: "the fetch failed")]) { $1 }
        }
        var status = plain(status, "lastError")
        if let progress = status["progress"] as? [String: Any] { status["progress"] = plain(progress, "reason") }
        if let attempts = status["recentAttempts"] as? [[String: Any]] {
            status["recentAttempts"] = attempts.map { plain($0, "error") }
        }
        return JSONValue(status) ?? .null
    }
}

nonisolated private extension JSONValue {
    /// What isn't an object has no members.
    static func object(of json: String) -> JSONValue { JSONValue(ofPage: json) ?? .null }
}
