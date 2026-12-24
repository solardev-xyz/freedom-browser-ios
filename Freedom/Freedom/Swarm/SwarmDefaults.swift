import Foundation

enum SwarmDefaults {
    /// Gnosis RPC bee-lite uses in light mode and the fallback the
    /// `ant_storage_*` calls fall back to. Independent of
    /// the servers in the chain's settings; ant's own
    /// chain reads go through the installed chain transport first.
    static let pinnedGnosisRPC = "https://rpc.gnosischain.com"
}
