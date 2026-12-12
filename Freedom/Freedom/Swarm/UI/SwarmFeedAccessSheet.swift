import SwiftUI

/// Feed-write approval sheet. First-grant flow shows the
/// identity-mode picker; the choice persists immutably on
/// `SwarmFeedIdentity` because flipping it later would orphan
/// existing feeds (different signing key → different SOC ownership).
/// Subsequent grants for the same origin skip the picker entirely.
@MainActor
struct SwarmFeedAccessSheet: View {
    @Environment(Vault.self) private var vault
    @Environment(SwarmFeedStore.self) private var feedStore
    @Environment(SwarmPermissionStore.self) private var permissionStore
    @Environment(\.dismiss) private var dismiss

    let approval: ApprovalRequest
    let details: SwarmFeedAccessDetails

    @State private var pickedMode: SwarmFeedIdentityMode = .appScoped
    @State private var grantAutoApprove: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ApprovalOriginStrip(
                        origin: approval.origin,
                        caption: captionText
                    )
                    switch vault.state {
                    case .empty:
                        Label("Set up a wallet first, then try again.",
                              systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    case .locked:
                        ApprovalUnlockStrip()
                    case .unlocked:
                        unlockedBody
                    }
                }
                .padding(20)
            }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        approval.decide(.denied)
                        dismiss()
                    }
                }
            }
            // Sheet was opened only because the vault was locked at
            // request time (the bridge's auto-approve path requires an
            // unlocked vault; see `feedPromptSkippable`). Once the
            // user unlocks, honor the existing auto-approve grant and
            // skip the sheet body — re-asking would defeat the whole
            // "auto" part. A first grant (the picker) and a missing feed
            // grant (after a disconnect) must always show the sheet.
            .task(id: vault.state) {
                let origin = approval.origin.key
                guard !details.isFirstGrant,
                      vault.state == .unlocked,
                      permissionStore.hasFeedGrant(origin),
                      isSigning ? permissionStore.isAutoApproveSigning(origin: origin)
                                : permissionStore.isAutoApproveFeeds(origin: origin)
                else { return }
                approval.decide(.approved)
                dismiss()
            }
        }
    }

    /// Feed and signing requests share one grant tier but deserve
    /// distinct copy — a raw SOC write / identity disclosure isn't
    /// "creating a feed", and the user should understand it reveals
    /// this site's publisher address (desktop's "Publisher Signing"
    /// prompt makes the same distinction).
    private var captionText: String {
        switch details.scope {
        case .feed(let name):
            return "This site wants to create feed “\(name)”"
        case .signing:
            return "This site wants to sign Swarm chunks with its "
                + "publisher key, which reveals its publisher address"
        case .encryptionKey(nil):
            return "This site wants its encryption key, a key Freedom keeps "
                + "for this site only, so others can encrypt to it. It "
                + "isn't your publisher key and can't sign."
        case .encryptionKey(let count?):
            return "This site wants to use its encryption key to agree on "
                + "secret keys with \(count == 1 ? "one other key" : "\(count) other keys"), "
                + "for encrypting to and from them. It can't sign with it."
        }
    }

    private var navigationTitleText: String {
        switch details.scope {
        case .feed: return "Allow feed access"
        case .signing: return "Allow publisher signing"
        case .encryptionKey: return "Allow encryption key"
        }
    }

    @ViewBuilder private var unlockedBody: some View {
        if details.isFirstGrant {
            identityModeCard
        }
        autoApproveToggle
        PrimaryActionButton(
            title: "Allow",
            systemImage: "checkmark",
            action: approve
        )
    }

    private var identityModeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Signing key", selection: $pickedMode) {
                Text("App-scoped").tag(SwarmFeedIdentityMode.appScoped)
                Text("Bee wallet").tag(SwarmFeedIdentityMode.beeWallet)
            }
            .pickerStyle(.segmented)
            Text(modeExplainer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var modeExplainer: String {
        switch pickedMode {
        case .appScoped:
            return "A dedicated key for this site. Cryptographically isolated from your wallet."
        case .beeWallet:
            return "Sign with your Bee node’s main key. Useful when a site needs a known funded identity."
        }
    }

    private var autoApproveToggle: some View {
        ApprovalAutoApproveCard(
            label: isSigning
                ? "Skip approval when this site signs with its identity"
                : "Skip approval for future feed writes from this site",
            caption: "You can turn this off in Settings → Swarm → Connected sites.",
            isOn: $grantAutoApprove
        )
    }

    /// Signing and feeds are separate tiers with their own auto-approve
    /// (SWIP §"Permission Tiers"): this sheet's toggle sets the one for
    /// what the site asked to do.
    private var isSigning: Bool {
        switch details.scope {
        case .signing, .encryptionKey: return true
        case .feed: return false
        }
    }

    private func approve() {
        if details.isFirstGrant {
            // For appScoped, publisher index is allocated inside
            // setFeedIdentity at insert time — keeps two concurrent
            // approval flows from different origins from racing to
            // the same index.
            feedStore.setFeedIdentity(
                origin: approval.origin.key,
                identityMode: pickedMode
            )
        }
        if grantAutoApprove {
            if isSigning {
                permissionStore.setAutoApproveSigning(origin: approval.origin.key, enabled: true)
            } else {
                permissionStore.setAutoApproveFeeds(origin: approval.origin.key, enabled: true)
            }
        }
        approval.decide(.approved)
        dismiss()
    }
}
