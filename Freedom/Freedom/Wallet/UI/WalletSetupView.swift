import SwiftUI

/// First screen without a wallet: a new one, one the user has the phrase of,
/// or one from a backup.
@MainActor
struct WalletSetupView: View {
    @Environment(PhoneWallet.self) private var wallet

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Set up your wallet")
                        .font(.title2).bold()
                    Text("Freedom has an Ethereum wallet of its own. Its keys stay in this phone's Keychain, and no website or server ever sees them.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !wallet.hasPasscode { NoPasscodeNote() }

                VStack(spacing: 12) {
                    NavigationLink(value: WalletStep.create) {
                        SetupOptionCard(
                            icon: "sparkles",
                            title: "Create new wallet",
                            subtitle: "With a fresh 24-word recovery phrase. Takes a second."
                        )
                    }
                    NavigationLink(value: WalletStep.typePhrase(.newWallet)) {
                        SetupOptionCard(
                            icon: "arrow.down.doc",
                            title: "Import existing wallet",
                            subtitle: "From its recovery phrase of 12 to 24 words."
                        )
                    }
                }
                .buttonStyle(.plain)

                BackupChoices { _ = try await wallet.restore($0) }
            }
            .padding(20)
        }
    }
}

/// What it means that the phone has no passcode, before the user puts money
/// on it.
struct NoPasscodeNote: View {
    var body: some View {
        PromptNote(
            "This phone has no passcode. Whoever holds it can open the wallet, and a backup would stay on this phone. Set a passcode in the Settings app first, or keep the recovery phrase somewhere safe.",
            systemImage: "exclamationmark.triangle.fill", isWarning: true
        )
    }
}

private struct SetupOptionCard: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
