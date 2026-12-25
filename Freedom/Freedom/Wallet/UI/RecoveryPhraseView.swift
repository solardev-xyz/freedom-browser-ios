import SwiftUI
import UIKit

/// The recovery phrase on its way to the screen that shows it. iOS asks for
/// a face each time.
@MainActor
@Observable
final class PhraseReveal {
    fileprivate(set) var words: [String]?
    private(set) var failure: String?

    func show(_ wallet: PhoneWallet) async {
        failure = nil
        do {
            words = try await wallet.phrase()
            if let main = wallet.accounts.first { PhraseReminder.settle(main.address) }
        } catch {
            failure = WalletFailure.text(error)
        }
    }
}

extension View {
    func revealsPhrase(_ reveal: PhraseReveal) -> some View {
        navigationDestination(item: Binding(get: { reveal.words }, set: { reveal.words = $0 })) {
            RecoveryPhraseView(words: $0)
        }
    }
}

/// Whether the user still has to hear once that the phrase is worth writing
/// down. A wallet is known by its main account's address.
enum PhraseReminder {
    static let key = "phraseReminderSettledFor"

    static func settle(_ address: String) {
        UserDefaults.standard.set(address.lowercased(), forKey: key)
    }

    static func isDue(for address: String, settled: String) -> Bool { settled != address.lowercased() }
}

/// Displays the recovery phrase in a numbered grid. Reached only via
/// `PhraseReveal`, so landing here means that the user has just shown who
/// they are.
@MainActor
struct RecoveryPhraseView: View {
    let words: [String]
    @State private var isRevealed: Bool = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                warning
                if isRevealed {
                    wordGrid
                    HStack(spacing: 12) {
                        Button {
                            copyPhrase()
                        } label: {
                            Label("Copy all", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        Button("Hide") { isRevealed = false }
                            .buttonStyle(.bordered)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    hiddenCard
                }
            }
            .padding(20)
        }
        .navigationTitle("Recovery phrase")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { _, new in
            // Hide on background/inactive so snapshots / app switcher
            // previews don't leak the words. Also guards against a user
            // walking away mid-reveal.
            if new != .active { isRevealed = false }
        }
    }

    private func copyPhrase() {
        // 60s expiry + .localOnly = no iCloud Universal Clipboard, gone
        // from the pasteboard after a minute even if the user forgets
        // to clear it. `public.utf8-plain-text` is the UTI for Text.
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": words.joined(separator: " ")]],
            options: [
                .expirationDate: Date().addingTimeInterval(60),
                .localOnly: true,
            ]
        )
    }

    private var warning: some View {
        Label {
            Text("Anyone with these \(words.count) words can access your wallet. Don't share them. Don't photograph them. Write them down offline.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(.orange)
        }
        .padding()
        .background(Color.orange.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var hiddenCard: some View {
        Button {
            isRevealed = true
        } label: {
            VStack(spacing: 12) {
                Image(systemName: "eye.slash.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Tap to reveal")
                    .font(.subheadline)
                Text("Make sure no one is looking over your shoulder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private var wordGrid: some View {
        LazyVGrid(
            columns: [GridItem(.flexible()), GridItem(.flexible())],
            spacing: 8
        ) {
            ForEach(Array(words.enumerated()), id: \.offset) { idx, word in
                HStack(spacing: 6) {
                    Text("\(idx + 1).")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 26, alignment: .trailing)
                    Text(word)
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 10)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}
