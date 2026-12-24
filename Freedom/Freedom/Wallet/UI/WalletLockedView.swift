import CoreKit
import SwiftUI

@MainActor
struct WalletLockedView: View {
    @Environment(PhoneWallet.self) private var wallet
    var note: String?
    @State private var isWorking = false
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if wallet.hasLostItsKey {
                    LostKeyView()
                } else {
                    Label("Wallet locked", systemImage: "lock.fill").font(.headline)
                    if let note { Text(note).font(.subheadline).foregroundStyle(.secondary) }
                    if wallet.isGuarded, !wallet.hasPasscode {
                        PromptNote(
                            "This phone has no passcode any more. Set one in the Settings app to open your wallet.",
                            systemImage: "exclamationmark.triangle.fill", isWarning: true
                        )
                    }
                    PrimaryActionButton(title: "Unlock", systemImage: "faceid", isWorking: isWorking) {
                        Task { await unlock() }
                    }
                    if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
                }
            }
            .padding(20)
        }
    }

    private func unlock() async {
        (isWorking, failure) = (true, nil)
        do { try await wallet.unlock() } catch { failure = WalletFailure.text(error) }
        isWorking = false
    }
}

/// The app's files came from another phone's backup, and the Keychain's key
/// doesn't go into one.
private struct LostKeyView: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(WalletNodes.self) private var nodes
    @State private var isAskingToRemove = false
    /// A Swarm node's address that nobody can say the owner of.
    @State private var unownedNode: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The wallet's key isn't on this phone", systemImage: "key.slash").font(.headline)
            Text("That happens when a phone was set up from a backup. The key never leaves the phone it was made on. Your recovery phrase or a backup of the wallet brings it back, with its accounts.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if wallet.isGuarded, !wallet.hasPasscode {
            PromptNote(
                "Set a passcode in the Settings app first. Without one, this phone can't keep the wallet as it was.",
                systemImage: "exclamationmark.triangle.fill", isWarning: true
            )
        } else {
            BackupChoices(isOffered: { $0.is_this_wallets != false }) { _ = try await wallet.recover($0) }
            NavigationLink(value: WalletStep.typePhrase(.lostKey)) {
                Label("Type in the recovery phrase", systemImage: "keyboard").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button("Unlock again") { Task { await act { try await wallet.unlock() } } }
                .frame(maxWidth: .infinity)
            Button("Remove it from this phone", role: .destructive) { isAskingToRemove = true }
                .frame(maxWidth: .infinity)
                .confirmationDialog("Remove this wallet?", isPresented: $isAskingToRemove, titleVisibility: .visible) {
                    Button("Remove wallet", role: .destructive) { remove(node: nil) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Its accounts' names and the sites connected to it are deleted from this phone. Only the recovery phrase or a backup brings the wallet back.")
                }
                .confirmationDialog(
                    "What about your Swarm node?",
                    isPresented: Binding(get: { unownedNode != nil }, set: { if !$0 { unownedNode = nil } }),
                    titleVisibility: .visible, presenting: unownedNode
                ) { address in
                    Button("Keep its identity") { remove(node: (address, true)) }
                    Button("Delete it with the wallet", role: .destructive) { remove(node: (address, false)) }
                    Button("Cancel", role: .cancel) {}
                } message: { address in
                    Text("The node \(address.shortenedHex()) has an identity on this phone, and nothing says whether it was this wallet's. If it was its own, it may have money or storage that nothing else can reach.")
                }
        }
        if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
    }

    private func remove(node: (address: String, isKept: Bool)?) {
        Task {
            await act {
                do {
                    try await nodes.whileStopped { try await wallet.discard(node: node) }
                } catch let error as CoreError {
                    guard let address = error.unownedNode else { throw error }
                    unownedNode = address
                }
            }
        }
    }

    private func act(_ body: () async throws -> Void) async {
        failure = nil
        do { try await body() } catch { failure = WalletFailure.text(error) }
    }
}
