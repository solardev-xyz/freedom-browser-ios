import Foundation

/// Well-known UserDefaults keys the wallet feature persists. Centralised
/// so any typo (`walletActiveChainID` vs `wallet.activeChainID` vs
/// `walletActiveChainId`) trips at compile-time instead of silently
/// fragmenting storage.
enum WalletDefaults {
    static let activeChainID = "walletActiveChainID"
    /// Of the app before the engine, which `OldStores` reads: the wallet list
    /// (JSON, display order) and the active wallet's index.
    static let userWallets = "userWallets"
    static let activeUserWalletIndex = "activeUserWalletIndex"

    /// Single read path for the active chain: the pages and the wallet's
    /// screens must agree on it.
    /// Falls back to the default chain when nothing was persisted yet
    /// or the persisted chain was since removed from the store.
    @MainActor
    static func activeChain(in chainStore: ChainStore) -> Chain {
        let raw = UserDefaults.standard.integer(forKey: activeChainID)
        let id = raw == 0 ? Chain.defaultChain.id : raw
        return chainStore.chain(id: id) ?? Chain.defaultChain
    }

    /// Single write path for the active chain. Use this from both the
    /// wallet UI's chain picker and for a page's `wallet_switchEthereumChain`:
    /// it guarantees exactly one `walletActiveChainChanged`
    /// notification per real change, regardless of which surface drove it.
    @MainActor
    static func setActiveChainID(_ id: Int) {
        let current = UserDefaults.standard.integer(forKey: activeChainID)
        guard current != id else { return }
        UserDefaults.standard.set(id, forKey: activeChainID)
        NotificationCenter.default.post(
            name: .walletActiveChainChanged,
            object: nil,
            userInfo: ["chainID": id]
        )
    }
}

extension Notification.Name {
    /// Posted when the user switches chains (via the wallet picker or a
    /// dapp's `wallet_switchEthereumChain`). `userInfo["chainID"]` carries
    /// the new Int chain ID. The pages hear `chainChanged`.
    static let walletActiveChainChanged = Notification.Name("walletActiveChainChanged")
}
