import SwiftUI

extension WalletCopy.Place {
    var words: String { self == .icloud ? "In iCloud Keychain" : "On this phone" }
    var symbol: String { self == .icloud ? "icloud.fill" : "iphone" }
}

extension WalletCopy {
    var madeWords: String { "Made \(madeAt.formatted(date: .abbreviated, time: .shortened))" }
}

/// The backups that a wallet can be brought back from, on a phone without it.
/// `recovers`: only its key is missing, and they have to be of the same one.
@MainActor
struct BackupChoices: View {
    @Environment(PhoneWallet.self) private var wallet
    var recovers = false

    @State private var found: PhoneWallet.Copies?
    @State private var working: WalletCopy.ID?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Backups").font(.headline)
                Spacer()
                Button("Look again", systemImage: "arrow.clockwise") { Task { await look() } }
                    .font(.caption)
                    .disabled(found == nil && failure == nil)
            }
            if let found {
                let copies = found.copies.filter { !recovers || $0.is_this_wallets != false }
                let old = found.onlyOld.filter { !recovers || wallet.accounts.first?.address ?? $0.address == $0.address }
                ForEach(copies, content: card)
                if !old.isEmpty {
                    Text("From an earlier version of Freedom").font(.subheadline).foregroundStyle(.secondary)
                    ForEach(old) { OldWalletCard(wallet: $0, recovers: recovers) }
                }
                if copies.isEmpty, old.isEmpty {
                    Text("There is no backup on this phone. On a new phone, iCloud Keychain can need a while to bring it, and it has to be on.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if found.unread > 0 { UnreadBackupsText(count: found.unread) }
            } else if failure == nil {
                ProgressView()
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
        .task { await look() }
    }

    private func card(_ copy: WalletCopy) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(copy.place.words, systemImage: copy.place.symbol).font(.subheadline.weight(.semibold))
            ExactText(text: Hex.checksummed(copy.address), style: .caption1)
            Text(copy.madeWords).font(.caption).foregroundStyle(.secondary)
            Button {
                Task { await use(copy) }
            } label: {
                HStack {
                    if working == copy.id { ProgressView() }
                    Text("Restore this wallet")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(working != nil)
        }
        .promptCard()
    }

    private func look() async {
        failure = nil
        do { found = try await wallet.copies() } catch { failure = WalletFailure.text(error) }
    }

    private func use(_ copy: WalletCopy) async {
        (working, failure) = (copy.id, nil)
        do {
            _ = try await recovers ? wallet.recover(copy) : wallet.restore(copy)
        } catch {
            failure = WalletFailure.text(error)
        }
        working = nil
    }
}

struct UnreadBackupsText: View {
    let count: Int

    var body: some View {
        Text(
            count == 1
                ? "There is another backup that this version of the app can't read."
                : "There are \(count) more backups that this version of the app can't read."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// The backups of the wallet on this phone, and those of others, in the
/// wallet's settings. Without a wallet, there are only others.
@MainActor
struct BackupSections: View {
    @Environment(PhoneWallet.self) private var wallet
    /// Which backups there are, for whoever shows this.
    @Binding var found: PhoneWallet.Copies?

    @State private var isWorking = false
    @State private var failure: String?

    var body: some View {
        Section {
            if let found {
                // Nothing says whose the wallet is, so any may be its own.
                let shown = hasWallet ? found.copies.filter { $0.is_this_wallets != false } : found.copies
                ForEach(shown, content: row)
                if shown.isEmpty {
                    if hasWallet {
                        Label("No backup", systemImage: "exclamationmark.icloud").foregroundStyle(.orange)
                        Button("Back up now") { Task { await act { try await wallet.makeCopy() } } }
                    } else {
                        Text("No backups").foregroundStyle(.secondary)
                    }
                }
                Button("Look again") { Task { await act {} } }
                if found.unread > 0 { UnreadBackupsText(count: found.unread) }
            } else {
                ProgressView()
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        } header: {
            Text(hasWallet ? "Backup" : "Backups")
        } footer: {
            Text(footer)
        }
        .disabled(isWorking)
        .task { await act {} }
        // It asks for a list row: a dialog on the section would be shown
        // once for each.
        if hasWallet, let others = found?.copies.filter({ $0.is_this_wallets == false }), !others.isEmpty {
            Section("Backups of other wallets") { ForEach(others, content: row) }.disabled(isWorking)
        }
        if let old = found?.old, !old.isEmpty {
            Section("From an earlier version of Freedom") { ForEach(old, content: row) }.disabled(isWorking)
        }
    }

    private var hasWallet: Bool { wallet.state != .none }

    private var footer: String {
        if !hasWallet {
            return "To bring a wallet back, choose Wallet in the menu and restore its backup there."
        }
        if !wallet.hasPasscode {
            return "This phone has no passcode, so a backup stays on this phone. Only the recovery phrase brings the wallet to another one."
        }
        if found?.copies.contains(where: { $0.is_this_wallets != false }) == false {
            return "This phone has no backup of this wallet. It may have been deleted on another device, or iCloud Keychain is off."
        }
        return "A backup is saved to iCloud Keychain, if that is on. Whoever has your Apple Account and the passcode of one of your devices can read it."
    }

    private func row(_ copy: WalletCopy) -> some View {
        BackupRow(
            place: copy.place, detail: "\(copy.address.shortenedHex()) · \(copy.madeWords)", name: "backup",
            warning: copy.place == .icloud
                ? "It goes from iCloud Keychain on all of your devices. Without it, only the recovery phrase brings this wallet back."
                : "Without it, only the recovery phrase brings this wallet back."
        ) { Task { await act { try await wallet.delete(copy) } } }
    }

    private func row(_ old: OldWallet) -> some View {
        BackupRow(
            place: old.place, detail: old.address.shortenedHex(), name: "old wallet",
            warning: old.place == .icloud
                ? "It goes from iCloud Keychain on all of your devices. A device that still has the earlier version of Freedom loses this wallet. Without a backup, only the recovery phrase brings it back."
                : "Without a backup, only the recovery phrase brings this wallet back."
        ) { Task { await act { try await wallet.delete(old) } } }
    }

    /// Whatever became of it, the list says what is there.
    private func act(_ body: () async throws -> Void) async {
        (isWorking, failure) = (true, nil)
        do { try await body() } catch { failure = WalletFailure.text(error) }
        do { found = try await wallet.copies() } catch { failure = failure ?? WalletFailure.text(error) }
        isWorking = false
    }
}

/// A wallet in the Keychain, which the user can delete there.
private struct BackupRow: View {
    let place: WalletCopy.Place
    let detail: String
    let name: String
    let warning: String
    let delete: () -> Void
    @State private var isAsking = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Label(place.words, systemImage: place.symbol)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Delete", role: .destructive) { isAsking = true }
                .buttonStyle(.borderless)
                .confirmationDialog("Delete this \(name)?", isPresented: $isAsking, titleVisibility: .visible) {
                    Button("Delete \(name)", role: .destructive, action: delete)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(warning)
                }
        }
    }
}
