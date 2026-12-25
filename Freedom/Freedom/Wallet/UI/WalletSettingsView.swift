import SwiftUI

/// The wallet's own settings, from the Settings hub: its backups, the phrase
/// and a key to write down, and its end.
@MainActor
struct WalletSettingsView: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(OldAppImport.self) private var oldApp
    @Environment(WalletNodes.self) private var nodes

    @State private var reveal = PhraseReveal()
    @State private var revealedKey: RevealedPrivateKey?
    @State private var copies: PhoneWallet.Copies?
    @State private var isAskingToDelete = false
    @State private var isDeleting = false
    @State private var failure: String?

    var body: some View {
        Form {
            if oldApp.state != .done || wallet.state == .unknown {
                Text("Open your wallet first. Its settings are here then.").foregroundStyle(.secondary)
            } else if wallet.state == .none {
                Text("There is no wallet on this phone.").foregroundStyle(.secondary)
                BackupSections(found: $copies)
            } else {
                if !wallet.isGuarded {
                    Text("This wallet was made on a phone without a passcode. It opens without asking who you are.")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                BackupSections(found: $copies)
                secrets
                Section {
                    Button("Delete wallet from this phone", role: .destructive) { isAskingToDelete = true }
                        .disabled(isDeleting)
                        .confirmationDialog("Delete this wallet?", isPresented: $isAskingToDelete, titleVisibility: .visible) {
                            Button("Delete wallet", role: .destructive) { Task { await delete() } }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(warning)
                        }
                } footer: {
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
            }
        }
        .navigationTitle("Wallet")
        .navigationBarTitleDisplayMode(.inline)
        .revealsPhrase(reveal)
        .navigationDestination(item: $revealedKey) { PrivateKeyView(key: $0) }
    }

    private var secrets: some View {
        Section {
            Button {
                Task { await reveal.show(wallet) }
            } label: {
                Label("Show recovery phrase", systemImage: "key.fill")
            }
            Button {
                Task { await revealKey() }
            } label: {
                Label("Show private key", systemImage: "key.horizontal.fill")
            }
            if let failure = reveal.failure { Text(failure).font(.caption).foregroundStyle(.red) }
        } footer: {
            Text("The recovery phrase controls every account and identity. The private key is the active wallet's (\(wallet.activeAccount?.name ?? "")), for another app's \"import private key\". Anyone with either can take what the wallet has.")
        }
    }

    /// A backup outlives it, and is another question.
    private var warning: String {
        let end = switch copies?.canRestore(wallet.accounts.first) {
        case true?: "Its backup stays, and can bring it back. You can delete that separately."
        case false?: "This phone has no backup of it: without the recovery phrase, everything in it is lost."
        case nil: "Without a backup or the recovery phrase, everything in it is lost."
        }
        return "It goes from this phone, and its connected sites with it. " + end
    }

    private func revealKey() async {
        failure = nil
        guard let account = wallet.activeAccount else { return }
        do {
            revealedKey = RevealedPrivateKey(
                address: Hex.checksummed(account.address), hex: Hex.prefixed(try await wallet.privateKey(of: account))
            )
        } catch {
            failure = WalletFailure.text(error)
        }
    }

    private func delete() async {
        (isDeleting, failure) = (true, nil)
        // The nodes run under its keys.
        do { try await nodes.whileStopped { try await wallet.delete() } } catch { failure = WalletFailure.text(error) }
        isDeleting = false
    }
}
