import Foundation

/// What a name leads to: content the browser serves under the name, or a
/// website it navigates to (a Tezos Domains `web:redirect_url`, or an HTTP
/// `web:content_url`).
enum NameResolution {
    case content(ENSResolvedContent)
    case web(URL, trust: ENSTrust)
}

/// `NameResolver`'s lookups for pages, so that tests can put a fake in its
/// place.
@MainActor
protocol ENSResolving: AnyObject {
    func resolveContent(_ name: String) async throws -> ENSResolvedContent
    /// A requirement, not just the extension's method: the tab holds an
    /// `any ENSResolving`, for which that one would always win.
    func resolveName(_ name: String) async throws -> NameResolution
}

extension ENSResolving {
    /// For what resolves content only: test fakes.
    func resolveName(_ name: String) async throws -> NameResolution {
        .content(try await resolveContent(name))
    }
}

/// Per-scheme-task cancellation marker for scheme handlers that
/// await ENS resolution before issuing the upstream fetch. The
/// existing `active` dict in each handler is keyed by
/// `dataTask.taskIdentifier`, which doesn't exist yet pre-resolve —
/// so `stop(_:)` flips this flag to signal the post-await branch
/// that it should bail out before opening a URLSession data task.
@MainActor
final class PendingResolution {
    var cancelled = false
}
