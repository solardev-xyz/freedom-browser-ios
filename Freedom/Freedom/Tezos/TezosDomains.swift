import Foundation

/// Tezos Domains names. freedom-core resolves them.
enum TezosDomains {
    /// A `.tez` name with non-empty labels, no whitespace, path or control
    /// characters (desktop `isTezosDomainName`).
    static func isName(_ value: some StringProtocol) -> Bool {
        let lower = value.lowercased()
        guard lower.hasSuffix(".tez"), lower.count <= 255 else { return false }
        for scalar in lower.unicodeScalars {
            let v = scalar.value
            if v <= 0x1f || v == 0x7f || " \t\n\r/?#".unicodeScalars.contains(scalar) { return false }
        }
        return lower.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty }
    }
}

/// Why a `.tez` name has no page. The reasons are freedom-core's.
enum TezosDomainsError: Error, Equatable {
    case notFound(reason: String)
    case unsupported(reason: String)
    /// Too few of the Tezos nodes answered.
    case unavailable(reason: String)
    /// The name publishes a regular website, but content was asked for.
    case notContent(URL)
    /// Its website is a name, and that one's is this again.
    case leadsBack
}
