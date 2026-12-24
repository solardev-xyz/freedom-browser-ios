import CoreKit
import Foundation
import Observation

/// A site that may use the Radicle node.
nonisolated struct RadicleSite: Decodable, Equatable, Identifiable, Sendable {
    private struct Rules: Decodable, Equatable, Sendable { let signing: Bool? }

    /// What its permissions are under.
    let origin: String
    private let connectedAt: Double
    private let lastUsed: Double
    private let signing: Bool?
    private let autoApprove: Rules?

    var id: String { origin }
    var connected: Date { Date(timeIntervalSince1970: connectedAt / 1000) }
    var used: Date { Date(timeIntervalSince1970: lastUsed / 1000) }

    /// It knows who the user is on Radicle, and may ask to write as them.
    var mayAskToWrite: Bool { signing == true }
    /// It may write without the user being asked each time.
    var writesAlways: Bool { autoApprove?.signing == true }
}

/// The sites that may use Radicle, as the engine has them. Pages hear here
/// that they no longer may, whoever took it back.
@MainActor
@Observable
final class RadicleSites: CoreListener {
    /// The one that was used last comes first.
    private(set) var all: [RadicleSite] = []

    @ObservationIgnored private let runtime: CoreRuntime
    @ObservationIgnored private let grants: SiteGrants<RadicleSite>
    @ObservationIgnored private let pages: CorePages

    init(runtime: CoreRuntime, pages: CorePages) {
        self.runtime = runtime
        self.pages = pages
        grants = SiteGrants(runtime: runtime, store: "radicle")
        runtime.add(self)
    }

    func began(_ run: CoreRuntime.Run) { if run.oldApp == .done { readAgain() } }
    func ended(_: CoreEnd) {}
    func heard(_ event: CoreEvent) { if grants.hasChanged(event) { readAgain() } }

    private func readAgain() { Task { try? await read() } }

    private func read() async throws {
        let now = try await grants.all()
        let before = all
        all = now
        for site in before where !all.contains(where: { $0.origin == site.origin }) {
            pages.tell(site.origin, .radicle("disconnect", ["origin": .string(site.origin)]))
        }
    }

    /// The site as the engine has it now, or nil if it isn't connected.
    func site(_ key: String) async throws -> RadicleSite? { try await grants.site(key) }

    // MARK: - For a page

    /// What the user has just agreed to, for the page that asked.
    nonisolated enum Gift: String, Sendable { case connection, writing, writingAlways }

    func give(_ gift: Gift, to document: PageDocument) async throws {
        let change: JSONValue = switch gift {
        case .connection: ["op": "connect"]
        case .writing: ["op": "signing"]
        case .writingAlways: ["op": "flag", "flag": "signing"]
        }
        try await grants.give(change, to: document)
    }

    func touch(_ document: PageDocument) async throws { try await grants.touch(document) }

    /// Whether a site that may write without asking may do so once more now:
    /// the engine counts, and there are only so many.
    func mayWrite(_ document: PageDocument) async throws -> Bool {
        let answer: Covered = try await runtime.ask(
            "approval.radicle_write", ["key": document.key], as: .page(document.context), deadline: .immediate
        )
        return answer.covered
    }

    nonisolated private struct Covered: Decodable { let covered: Bool }

    // MARK: - Taking back

    /// The site can ask again at any time.
    func disconnect(_ key: String) async throws {
        try await grants.revoke(of: key)
        try await read()
    }

    func stopWritingAlways(_ key: String) async throws {
        try await grants.revoke(["flag": "signing"], of: key)
        try await read()
    }
}
