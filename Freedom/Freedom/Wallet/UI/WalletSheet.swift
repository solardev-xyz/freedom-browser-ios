import SwiftUI

@MainActor
struct WalletSheet: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(OldAppImport.self) private var oldApp
    @Binding var isPresented: Bool
    /// A Send form to push the moment the wallet is open: an `ethereum:`
    /// payment link. Setup or unlock still come first; the request waits,
    /// then lands on top of the wallet home.
    var initialSend: SendRequest? = nil
    @State private var path = NavigationPath()
    @State private var pushedInitialSend = false

    private var isOpen: Bool { oldApp.state == .done && wallet.state == .unlocked }

    var body: some View {
        NavigationStack(path: $path) {
            home
                .navigationDestination(for: SendRequest.self) { request in
                    SendFlowView(chain: request.chain, recipient: request.recipient, amount: request.amount)
                }
                .navigationDestination(for: WalletStep.self) { step in
                    switch step {
                    case .create: WalletCreateView()
                    case .typePhrase(let purpose): PhraseForm(purpose: purpose)
                    }
                }
                .onChange(of: isOpen, initial: true) { _, _ in pushInitialSendIfOpen() }
                .navigationTitle("Wallet")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { isPresented = false }
                    }
                }
        }
        // Exposes a "close the whole sheet" action to deeply-pushed views
        // (send flow's Done button on the confirmation screen). Apple's
        // `.dismiss` only pops one nav level; this is a full-sheet close.
        .environment(\.closeWalletSheet, CloseWalletSheetAction { isPresented = false })
        // A wallet nobody uses is locked after a while.
        .simultaneousGesture(TapGesture().onEnded { wallet.touch() })
        .onAppear { wallet.touch() }
    }

    @ViewBuilder private var home: some View {
        switch oldApp.state {
        case .unknown, .working:
            WalletProgress(text: oldApp.state == .working ? "Bringing over what the app has kept…" : nil)
                // Nobody may have opened the engine yet.
                .task { if oldApp.state == .unknown { oldApp.tryAgain() } }
        case .needsWallet(let found):
            if found.isHere {
                WalletLockedView(note: "Your wallet has moved. Unlock it once more, so that its accounts, the connected sites and your history come over too.")
            } else {
                OldWalletView(found: found)
            }
        case .failed(let failure): OldAppFailureView(failure: failure)
        case .done:
            switch wallet.state {
            case .unknown: UnreadableWalletView()
            case .none: WalletSetupView()
            case .locked: WalletLockedView()
            case .unlocked: WalletHomeView()
            }
        }
    }

    private func pushInitialSendIfOpen() {
        guard let initialSend, !pushedInitialSend, isOpen else { return }
        pushedInitialSend = true
        path.append(initialSend)
    }
}

/// A screen that stays when the one under it changes: a wallet that was just
/// made is there already while its screen still says so.
enum WalletStep: Hashable {
    case create
    case typePhrase(PhrasePurpose)
}

private struct WalletProgress: View {
    let text: String?

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            if let text { Text(text).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The engine doesn't say what is there. That is no reason to offer a new
/// wallet.
private struct UnreadableWalletView: View {
    @Environment(PhoneWallet.self) private var wallet
    @State private var failure: String?

    var body: some View {
        if let failure {
            ScrollView {
                WalletFailureView(title: "Your wallet can't be read right now", message: failure) {
                    self.failure = nil
                }
                .padding(20)
            }
        } else {
            WalletProgress(text: nil).task {
                do { try await wallet.read() } catch { failure = WalletFailure.text(error) ?? "Try again." }
            }
        }
    }
}

struct CloseWalletSheetAction {
    let action: () -> Void
    @MainActor func callAsFunction() { action() }
}

private struct CloseWalletSheetKey: EnvironmentKey {
    static let defaultValue = CloseWalletSheetAction(action: {
        // Default fires when someone reaches for `@Environment(\.closeWalletSheet)`
        // outside WalletSheet's subtree (e.g. an Xcode preview). Loud in
        // debug; silent in release so real users don't crash on a missing
        // provider.
        assert(false, "closeWalletSheet called without a provider in scope")
    })
}

extension EnvironmentValues {
    var closeWalletSheet: CloseWalletSheetAction {
        get { self[CloseWalletSheetKey.self] }
        set { self[CloseWalletSheetKey.self] = newValue }
    }
}
