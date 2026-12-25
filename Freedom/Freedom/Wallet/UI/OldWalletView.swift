import SwiftUI

/// The first start after the update that brought the engine: the user's
/// wallet has to be opened once, to move there.
@MainActor
struct OldWalletView: View {
    @Environment(OldAppImport.self) private var oldApp
    let found: OldAppImport.Found
    @State private var isAskingToGoOn = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Bring your wallet over").font(.title2).bold()
                    Text("Freedom keeps your wallet in a new way. Open it once, and it moves there with its accounts, the connected sites and your history. Your old wallet stays until the new one has opened.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if found.wallets.count > 1 {
                    Text("There are two wallets here, and one of them can be used. The other one stays where it is.")
                        .font(.subheadline)
                }
                ForEach(found.wallets) { OldWalletCard(wallet: $0) }
                if found.unread > 0 || found.wallets.isEmpty { unread }
            }
            .padding(20)
        }
        .confirmationDialog("Go on without your old wallet?", isPresented: $isAskingToGoOn, titleVisibility: .visible) {
            Button("Go on without it", role: .destructive) { oldApp.goOnWithoutWallet() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The names of its accounts, the sites connected to it and the keys that sign those sites' feeds won't come over later. The wallet itself isn't deleted, and its recovery phrase brings it back.")
        }
    }

    private var unread: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(
                found.wallets.isEmpty
                    ? "Your wallet can't be read yet. iCloud Keychain may still be bringing it to this phone."
                    : "Another wallet here can't be read. iCloud Keychain may still be bringing it to this phone.",
                systemImage: "exclamationmark.icloud"
            )
            .font(.subheadline)
            Button { oldApp.tryAgain() } label: {
                Label("Look again", systemImage: "arrow.clockwise").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            NavigationLink(value: WalletStep.typePhrase(.oldWallet)) {
                Label("Type in the recovery phrase", systemImage: "keyboard").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Button("Go on without it", role: .destructive) { isAskingToGoOn = true }
                .frame(maxWidth: .infinity)
        }
        .promptCard()
    }
}

/// `recovers`: it is the wallet on this phone, which has lost its key.
struct OldWalletCard: View {
    @Environment(OldAppImport.self) private var oldApp
    @Environment(PhoneWallet.self) private var phone
    let wallet: OldWallet
    var recovers = false
    @State private var wantsCopy = false
    @State private var isWorking = false
    @State private var failure: String?

    /// It never left the phone before, so whether it may is a question.
    private var asksForCopy: Bool { wallet.place == .device && phone.hasPasscode }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(
                wallet.place == .icloud ? "Wallet in iCloud Keychain" : "Wallet on this phone",
                systemImage: wallet.place == .icloud ? "icloud.fill" : "iphone"
            )
            .font(.headline)
            ExactText(text: Hex.checksummed(wallet.address))
            if asksForCopy {
                Toggle("Also back it up to iCloud Keychain", isOn: $wantsCopy).font(.callout)
                Text("Until now this wallet was on this phone only.").font(.caption).foregroundStyle(.secondary)
            } else if wallet.place == .icloud {
                Text("It stays in iCloud Keychain too, as your backup and for your other devices.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            PrimaryActionButton(
                title: "Open wallet", busyTitle: "Opening…", systemImage: "faceid", isWorking: isWorking
            ) { Task { await open() } }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
        .promptCard()
    }

    private func open() async {
        (isWorking, failure) = (true, nil)
        do {
            // Without a passcode the copy stays on the phone, where the old
            // wallet was.
            try await oldApp.open(wallet, withCopy: asksForCopy ? wantsCopy : true, recovers: recovers)
        } catch {
            failure = WalletFailure.text(error)
        }
        isWorking = false
    }
}

/// Something of the old app's doesn't come over.
@MainActor
struct OldAppFailureView: View {
    @Environment(OldAppImport.self) private var oldApp
    let failure: OldAppImport.Failure
    @State private var isAskingToSkip = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                WalletFailureView(title: title, message: failure.why) { oldApp.tryAgain() }
                if failure.loss != nil {
                    Button("Go on without \(words)", role: .destructive) { isAskingToSkip = true }
                }
            }
            .padding(20)
        }
        .confirmationDialog("Go on without \(words)?", isPresented: $isAskingToSkip, titleVisibility: .visible) {
            Button("Go on", role: .destructive) { oldApp.skip() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(consequence)
        }
    }

    private var title: String { "Couldn't bring over \(words)" }

    private var consequence: String {
        switch failure.loss {
        case .claims:
            "Your sites and your storage come over. But when a site wants to use some of that storage, Freedom can't tell which one added it, and says that another site may be using it."
        case .store(.swarm):
            "They won't come over later, and have to ask you again. Your storage comes over, but Freedom can't tell which site added it, and says that another one may be using it."
        default:
            "They won't come over later. Your wallet isn't touched by this."
        }
    }

    private var words: String {
        switch failure.loss {
        case .store(let store): store.words
        case .claims: "which site added which storage"
        case nil: "your wallet"
        }
    }
}

private extension OldStores.Store {
    var words: String {
        switch self {
        case .accounts: "your accounts' names"
        case .dapp: "the sites connected to your wallet"
        case .swarm: "the sites connected to Swarm"
        case .manifests: "the sites' own settings"
        case .feeds: "the sites' feeds"
        case .radicle: "the sites connected to Radicle"
        case .published: "your uploads' history"
        case .payments: "your payments' history"
        }
    }
}
