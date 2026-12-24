import SwiftUI

/// Button style for the wallet's primary filled action. Used by
/// `PrimaryActionButton`, `NavigationLink`-driven send button, and any
/// future "go ahead and do the thing" affordance. Exists so the styling
/// doesn't drift between Button and NavigationLink call sites.
struct PrimaryActionStyle: ButtonStyle {
    var isEnabled: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(isEnabled ? Color.accentColor : Color.accentColor.opacity(0.3))
            .foregroundStyle(.white)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .fontWeight(.semibold)
    }
}

/// Monospaced address with the chrome used everywhere the wallet shows a
/// hex address — success screens, the placeholder home, future wallet home.
struct AddressPill: View {
    let address: String

    var body: some View {
        ExactText(text: address).promptCard()
    }
}

struct WalletFailureView: View {
    let title: String
    let message: String
    var action = "Try again"
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(.orange)
                Text(title).font(.title2).bold()
            }
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button(action, action: onRetry)
                .buttonStyle(.bordered)
        }
    }
}

/// Shown before the next payment while it isn't certain whether an earlier
/// one was sent.
struct UncertainTransactionNote: View {
    var body: some View {
        Label(
            "An earlier transaction may still go through. Look it up under Activity before you send this one.",
            systemImage: "questionmark.circle.fill"
        )
        .font(.callout)
        .foregroundStyle(.orange)
    }
}

/// Full-width accent-filled button with a busy state. Used for Create,
/// Import, Unlock — every primary-action surface in the wallet.
struct PrimaryActionButton: View {
    let title: String
    var busyTitle: String? = nil
    var systemImage: String? = nil
    var isWorking: Bool = false
    var isEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                if isWorking {
                    ProgressView().tint(.white)
                }
                if let systemImage, !isWorking {
                    Image(systemName: systemImage)
                }
                Text(isWorking ? (busyTitle ?? title) : title)
            }
        }
        .buttonStyle(PrimaryActionStyle(isEnabled: isEnabled))
        .disabled(!isEnabled || isWorking)
    }
}
