import SwiftUI

/// One tap makes a wallet with a new 24-word phrase. Nobody has to look at
/// the phrase here: it is in the wallet's settings, behind Face ID.
@MainActor
struct WalletCreateView: View {
    @Environment(PhoneWallet.self) private var wallet
    @State private var wantsCopy = true
    @State private var isWorking = false
    @State private var made: PhoneWallet.Made?
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let made {
                    WalletMadeView(title: "Wallet ready", made: made, isPhraseKnown: false)
                } else {
                    Text("Ready when you are").font(.title3).bold()
                    Text("The wallet gets a 24-word recovery phrase. It is what brings the wallet back if this phone is lost.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    BackupToggle(isOn: $wantsCopy)
                    PrimaryActionButton(
                        title: "Create wallet", busyTitle: "Creating…", isWorking: isWorking
                    ) { Task { await create() } }
                    if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
                }
            }
            .padding(20)
        }
        .navigationTitle("Create wallet")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isWorking)
    }

    private func create() async {
        (isWorking, failure) = (true, nil)
        do { made = try await wallet.create(withCopy: wantsCopy) } catch { failure = WalletFailure.text(error) }
        isWorking = false
    }
}

/// Whether the wallet's phrase is to be kept a second time.
@MainActor
struct BackupToggle: View {
    @Environment(PhoneWallet.self) private var wallet
    @Binding var isOn: Bool

    var body: some View {
        if wallet.hasPasscode {
            ApprovalAutoApproveCard(
                label: "Back up to iCloud Keychain",
                caption: isOn
                    ? "If iCloud Keychain is on, another device of yours can bring the wallet back. Whoever has your Apple Account and the passcode of one of your devices can read the backup."
                    : "Only the recovery phrase brings this wallet back. Write it down.",
                isOn: $isOn
            )
        } else {
            NoPasscodeNote()
            ApprovalAutoApproveCard(
                label: "Keep a backup on this phone",
                caption: "It can outlast the app, but not the phone.",
                isOn: $isOn
            )
        }
    }
}

/// A wallet that was just made, and what the user has of it besides this
/// phone.
@MainActor
struct WalletMadeView: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(\.closeWalletSheet) private var closeWalletSheet
    @State private var reveal = PhraseReveal()
    let title: String
    let made: PhoneWallet.Made
    /// The user has typed it in.
    let isPhraseKnown: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill").font(.title).foregroundStyle(.green)
                Text(title).font(.title2).bold()
            }
            Text("Your wallet address:").font(.subheadline).foregroundStyle(.secondary)
            AddressPill(address: Hex.checksummed(made.address))
            backup
            if !isPhraseKnown {
                Button { Task { await reveal.show(wallet) } } label: {
                    Label("Write down the recovery phrase", systemImage: "key.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                if let failure = reveal.failure { Text(failure).font(.caption).foregroundStyle(.red) }
            }
            Button("Done") { closeWalletSheet() }.buttonStyle(PrimaryActionStyle())
        }
        .revealsPhrase(reveal)
        .onAppear { if isPhraseKnown { PhraseReminder.settle(made.address) } }
    }

    @ViewBuilder private var backup: some View {
        if let copy = made.copy {
            PromptNote(
                copy.place == .icloud
                    ? "The backup is saved to iCloud Keychain, if that is on for this phone. Nobody can tell from here whether it has arrived there."
                    : "The backup is on this phone only.",
                systemImage: copy.place.symbol
            )
        } else {
            PromptNote(
                "There is no backup. Only the recovery phrase brings this wallet back.",
                systemImage: "exclamationmark.triangle.fill", isWarning: true
            )
        }
    }
}
