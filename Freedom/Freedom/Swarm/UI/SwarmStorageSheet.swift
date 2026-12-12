import SwiftUI

/// Storage-tier approval sheet (SWIP storage extension). Desktop's
/// "Storage Access" / "Add Storage" / "Sign In" prompts, with the same
/// warnings: the grant discloses the node's wallet address, which every
/// site that asks sees too; an added batch is the user's and stays with
/// the node; a sign-in message is written by Freedom, not the site.
/// A locked vault shows the unlock strip first.
@MainActor
struct SwarmStorageSheet: View {
    @Environment(Vault.self) private var vault
    @Environment(SwarmPermissionStore.self) private var permissionStore
    @Environment(\.dismiss) private var dismiss

    let approval: ApprovalRequest
    let details: SwarmStorageDetails

    @State private var autoApprove = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ApprovalOriginStrip(origin: approval.origin, caption: caption)
                    switch vault.state {
                    case .empty:
                        Label("Set up a wallet first, then try again.", systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    case .locked:
                        ApprovalUnlockStrip()
                    case .unlocked:
                        unlockedBody
                    }
                }
                .padding(20)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        approval.decide(.denied)
                        dismiss()
                    }
                }
            }
            // Opened only to unlock: once unlocked, go on without asking
            // again (the grant, or storage auto-approve, already answers).
            .task(id: vault.state) {
                guard vault.state == .unlocked,
                      details.operation == .unlock || details.approvesOnUnlock else { return }
                approval.decide(.approved)
                dismiss()
            }
        }
    }

    private var title: String {
        switch details.operation {
        case .grant, .unlock: "Storage Access"
        case .add: "Add Storage"
        case .signIn: "Sign In"
        }
    }

    private var caption: String {
        switch details.operation {
        case .grant, .unlock: "This site wants to provide storage for your node"
        case .add: "This site wants to add storage it paid for"
        case .signIn: "This site wants you to sign in with your node’s wallet"
        }
    }

    @ViewBuilder
    private var unlockedBody: some View {
        switch details.operation {
        case .grant, .unlock:
            notice(
                "The site learns your node’s wallet address, which every site that asks sees too. It can then add storage it paid for to your node and sign you in with that address. Storage it adds is yours: it stays with your node if you leave the site.",
                systemImage: "externaldrive"
            )
        case .add(let batch):
            addRows(batch)
            notice(
                (batch.verified ? "" : "Only one Gnosis source answered, so the size and date above are not verified. Your node checks the owner and balance again before it uses the storage. ")
                    + "The storage is yours and stays with your node. A relay sees what you upload through it; upload private files encrypted.",
                systemImage: batch.verified ? "externaldrive" : "exclamationmark.triangle"
            )
            autoApproveCard
        case .signIn(let domain):
            if let address = try? vault.signingKey(at: .beeWallet).ethereumAddress {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Signs in to \(domain) as").font(.caption).foregroundStyle(.secondary)
                    Text(Hex.checksummed(address)).font(.callout.monospaced()).textSelection(.enabled)
                }
            }
            notice(
                "Signing in proves to the site that you control the wallet that owns your storage. Freedom writes the sign-in message; the site cannot choose what you sign.",
                systemImage: "signature"
            )
            autoApproveCard
        }
        PrimaryActionButton(title: "Allow", systemImage: "checkmark", action: approve)
    }

    private func addRows(_ batch: SwarmStorageService.AddDescription) -> some View {
        VStack(spacing: 10) {
            row("Size", StampFormatting.bytes(batch.capacityBytes))
            row("Paid until", batch.expiresAt.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "—")
            if let host = batch.relayHost {
                row("Uploads through", host)
            }
            row("Read from Gnosis", batch.verified ? "Verified" : "One source, not verified")
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }

    private func notice(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var autoApproveCard: some View {
        ApprovalAutoApproveCard(
            label: "Don’t ask again for this site",
            caption: "Sign-ins, and storage this site already added, go ahead without asking. New storage still asks. You can turn this off in the site’s settings.",
            isOn: $autoApprove
        )
    }

    private func approve() {
        if autoApprove {
            permissionStore.setAutoApproveStorage(origin: approval.origin.key, enabled: true)
        }
        approval.decide(.approved)
        dismiss()
    }
}
