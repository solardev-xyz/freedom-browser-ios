import SwiftUI

/// What a phrase is typed in for.
enum PhrasePurpose: Hashable {
    /// A wallet on a phone without one.
    case newWallet
    /// The one on this phone, whose key is gone.
    case lostKey
    /// The one the app before the engine left, which doesn't read.
    case oldWallet
}

/// Where the user types a recovery phrase in. All usual lengths are taken,
/// though the app makes only 24 words itself.
@MainActor
struct PhraseForm: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(OldAppImport.self) private var oldApp
    @Environment(\.dismiss) private var dismiss
    let purpose: PhrasePurpose

    private enum Check: Equatable {
        case good(address: String)
        case bad(String)
    }

    @State private var phrase = ""
    @State private var check: Check?
    @State private var wantsCopy = true
    @State private var isOldOne = true
    @State private var isWorking = false
    @State private var made: PhoneWallet.Made?
    @State private var failure: String?
    @FocusState private var isTyping: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let made {
                    WalletMadeView(title: "Wallet imported", made: made, isPhraseKnown: true)
                } else {
                    editor
                    hint
                    if purpose == .oldWallet {
                        ApprovalAutoApproveCard(
                            label: "It is my old wallet's phrase",
                            caption: "Then its accounts keep their names. Turn this off for another wallet.",
                            isOn: $isOldOne
                        )
                    }
                    BackupToggle(isOn: $wantsCopy)
                    PrimaryActionButton(
                        title: title, busyTitle: "Working…", isWorking: isWorking, isEnabled: isGood
                    ) { Task { await use() } }
                    if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
                }
            }
            .padding(20)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isWorking)
        .task(id: phrase) { await look() }
    }

    private var title: String { purpose == .lostKey ? "Restore wallet" : "Import wallet" }
    private var isGood: Bool { if case .good = check { true } else { false } }
    private var words: [Substring] { phrase.split(whereSeparator: \.isWhitespace) }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recovery phrase").font(.subheadline).bold()
            Text("The 12 to 24 words, separated by spaces. They stay on this phone and are kept encrypted.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $phrase)
                .focused($isTyping)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 120)
                .padding(8)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                PasteButton(payloadType: String.self) { strings in
                    if let first = strings.first {
                        Task { @MainActor in phrase = first }
                    }
                }
                .labelStyle(.titleAndIcon)
                Spacer()
                if !phrase.isEmpty {
                    Button("Clear", role: .destructive) { phrase = "" }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    @ViewBuilder private var hint: some View {
        switch check {
        case .bad(let why): Label(why, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.red)
        case .good(let address):
            Label("Main account: \(address.shortenedHex())", systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.green)
        case nil: EmptyView()
        }
    }

    private func look() async {
        check = nil
        guard !words.isEmpty else { return }
        // Until the user has stopped typing.
        guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
        guard [12, 15, 18, 21, 24].contains(words.count) else {
            return check = .bad("A recovery phrase has 12, 15, 18, 21 or 24 words. There are \(words.count) here.")
        }
        do {
            let address = try await wallet.address(ofPhrase: phrase)
            if !Task.isCancelled { check = .good(address: Hex.checksummed(address)) }
        } catch {
            if !Task.isCancelled { check = WalletFailure.text(error).map(Check.bad) }
        }
    }

    private func use() async {
        (isWorking, failure, isTyping) = (true, nil, false)
        defer { isWorking = false }
        do {
            switch purpose {
            case .newWallet: made = try await wallet.restore(phrase: phrase, withCopy: wantsCopy)
            case .lostKey:
                PhraseReminder.settle(try await wallet.recover(phrase: phrase, withCopy: wantsCopy).address)
                dismiss()
            case .oldWallet:
                try await oldApp.open(phrase: phrase, isOldOne: isOldOne, withCopy: wantsCopy)
                dismiss()
            }
            phrase = ""
        } catch {
            failure = WalletFailure.text(error)
        }
    }
}
