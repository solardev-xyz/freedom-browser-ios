import CoreKit
import Foundation

/// The file in which a website on Swarm says what it needs. It is read as
/// the site's pages are: by the site's name, if it has one, and from the
/// node. What it says is for the engine to judge.
@MainActor
struct SwarmManifestFile {
    /// Where on Swarm a name leads, or nil if it leads elsewhere.
    let resolve: (_ name: String) async throws -> String?
    var gateway = SwarmGateway()

    /// More than the engine takes is as wrong as twice as much.
    private static let most = 8 << 10
    /// For so long the node may say nothing.
    private static let idle: TimeInterval = 15

    func read(_ address: URL) async throws -> (status: Int, body: Data) {
        guard let host = address.host(), address.scheme == "bzz" else { throw SwarmGateway.Failure.error }
        var site = host
        if let name = address.ensName {
            guard let found = try await resolve(name) else { throw SwarmGateway.Failure.error }
            site = found
        }
        var request = try gateway.request("GET", "/bzz/\(site)\(address.path())")
        request.timeoutInterval = Self.idle
        let exchange = gateway.send(request)
        let head = try await exchange.head()
        guard head.isOK else { return (head.status, Data()) }
        return (head.status, try await exchange.whole(upTo: Self.most + 1, cut: true, into: CoreHTTP.Held()))
    }
}

extension SwarmManifestFile {
    init(names: NameResolver) {
        self.init { name in
            let content = try await names.resolveContent(name)
            return content.codec == .bzz ? content.contentRef + content.basePath : nil
        }
    }
}
