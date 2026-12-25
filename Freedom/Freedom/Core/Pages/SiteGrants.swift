import CoreKit
import Foundation

/// One of the engine's lists of what sites may do (freedom-core's design
/// 0012). It writes them, and the app only reads and asks.
@MainActor
struct SiteGrants<Site: Decodable & Sendable> {
    let runtime: CoreRuntime
    /// `dapp`, `swarm` or `radicle`.
    let store: String

    /// The one that was used last comes first.
    func all() async throws -> [Site] { try await records(of: nil) }

    /// As the engine has it now, or nil for a site that isn't connected.
    func site(_ key: String) async throws -> Site? { try await records(of: key).first }

    private func records(of key: String?) async throws -> [Site] {
        let found: Records<Site> = try await runtime.ask(
            "approval.grants", Named(store: store, key: key), deadline: .immediate
        )
        return found.records
    }

    func hasChanged(_ event: CoreEvent) -> Bool {
        event.name == "approval.changed" && event.data(Changed.self)?.store == store
    }

    // MARK: - For a page

    /// What the user has just agreed to, for the page that asked.
    func give(_ change: JSONValue, to document: PageDocument) async throws {
        let given: Given = try await runtime.ask(
            "approval.grant", Change(store: store, change: change), as: .page(document.context), deadline: .immediate
        )
        // Only a connected site gets anything more, and it isn't any more.
        guard given.grant != nil else { throw PageRefusal.disconnected }
    }

    /// It has used what it may do.
    func touch(_ document: PageDocument) async throws {
        let _: Ignored = try await runtime.ask(
            "approval.touch", Named(store: store), as: .page(document.context), deadline: .immediate
        )
    }

    // MARK: - Taking back

    /// `"grant"` is all of it. The site can ask again at any time.
    func revoke(_ what: JSONValue = "grant", of key: String) async throws {
        let _: Ignored = try await runtime.ask(
            "approval.revoke", Revoked(store: store, key: key, what: what), deadline: .immediate
        )
    }
}

nonisolated private struct Changed: Decodable { let store: String }
nonisolated private struct Records<Site: Decodable & Sendable>: Decodable, Sendable { let records: [Site] }
nonisolated private struct Named: Encodable { let store: String; var key: String? }
nonisolated private struct Given: Decodable { let grant: Ignored? }
nonisolated private struct Change: Encodable { let store: String; let change: JSONValue }
nonisolated private struct Revoked: Encodable { let store, key: String; let what: JSONValue }
