import SwiftUI

/// The wallet picker (the Send screen's asset picker, for wallets): tap
/// selects and pops back; swipe renames or hides; Edit reorders; hidden
/// wallets sit at the bottom with a Show action; Add wallet derives the
/// next one under the recovery phrase.
@MainActor
struct WalletsListView: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editMode) private var editMode
    @State private var renaming: WalletAccount?
    @State private var isAdding = false
    @State private var nameDraft = ""
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                ForEach(wallet.visibleAccounts) { account in
                    Button {
                        if editMode?.wrappedValue.isEditing == true { return }
                        act(thenDismiss: true) { try await wallet.activate(account.index) }
                    } label: {
                        row(account)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !account.isMain {
                            Button { act { try await wallet.hide(account) } } label: { Label("Hide", systemImage: "eye.slash") }
                                .tint(.orange)
                        }
                        Button {
                            nameDraft = account.name
                            renaming = account
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                    .moveDisabled(account.isMain)
                }
                .onMove { source, destination in
                    act { try await wallet.move(fromOffsets: source, toOffset: destination) }
                }
            } footer: {
                Text("Every wallet comes from your recovery phrase. The main one stays first. Hiding one disconnects its sites.")
            }

            if !wallet.hiddenAccounts.isEmpty {
                Section("Hidden wallets") {
                    ForEach(wallet.hiddenAccounts) { account in
                        HStack {
                            row(account)
                            Button("Show") { act { try await wallet.show(account) } }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                }
            }

            Section {
                Button {
                    nameDraft = ""
                    isAdding = true
                } label: {
                    Label("Add wallet", systemImage: "plus")
                }
            } footer: {
                Text("Derives \(WalletAccount.defaultName(for: (wallet.accounts.map(\.index).max() ?? 0) + 1)) from the same recovery phrase. Hidden wallets keep their place; a new one never reuses it.")
            }
        }
        .navigationTitle("Wallets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if wallet.visibleAccounts.count > 2 { EditButton() }
            }
        }
        .alert("Rename wallet", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $nameDraft)
            Button("Save") {
                if let renaming { act { try await wallet.rename(renaming, to: nameDraft) } }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("New wallet", isPresented: $isAdding) {
            TextField("Name", text: $nameDraft)
            Button("Add") {
                act(thenDismiss: true) { try await wallet.addAccount(named: nameDraft) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A new wallet under the same recovery phrase. It becomes the active one.")
        }
        .alert(
            "That didn't work", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
            presenting: failure
        ) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
    }

    private func act(thenDismiss: Bool = false, _ body: @escaping () async throws -> Void) {
        Task {
            do {
                try await body()
                if thenDismiss { dismiss() }
            } catch {
                failure = WalletFailure.text(error)
            }
        }
    }

    private func row(_ account: WalletAccount) -> some View {
        HStack(spacing: 12) {
            Image(systemName: account.isMain ? "wallet.bifold.fill" : "wallet.bifold")
                .font(.title3)
                .foregroundStyle(account.hidden ? .secondary : .primary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.name).font(.callout.weight(.semibold)).foregroundStyle(account.hidden ? .secondary : .primary)
                Text(Hex.checksummed(account.address).shortenedHex())
                    .font(.caption2).monospaced().foregroundStyle(.secondary)
            }
            Spacer()
            if account.index == wallet.activeIndex {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}
