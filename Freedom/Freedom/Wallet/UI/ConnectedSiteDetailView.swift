import SwiftUI

/// What a site may do with the wallet. Its pages hear of a change at once.
@MainActor
struct ConnectedSiteDetailView: View {
    @Environment(SiteConnections.self) private var sites
    @Environment(PhoneWallet.self) private var wallet
    @Environment(ChainStore.self) private var chainStore
    @Environment(\.dismiss) private var dismiss

    let origin: OriginIdentity
    let host: String?

    @State private var isShowingRevokeConfirm = false
    @State private var failure: String?

    var body: some View {
        List {
            Section { originRow }
            if let site = sites[origin.key] {
                Section("Connection") {
                    accountRow(site)
                    ApprovalLabeledRow(
                        label: "Connected",
                        value: Self.formatter.localizedString(for: site.connected, relativeTo: .now)
                    )
                    ApprovalLabeledRow(
                        label: "Last used",
                        value: Self.formatter.localizedString(for: site.used, relativeTo: .now)
                    )
                }
                if site.signsAlways || !site.rules.isEmpty { always(site) }
                Section {
                    Button("Disconnect", role: .destructive) { isShowingRevokeConfirm = true }
                } footer: {
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
            } else {
                Text("This site isn't connected to your wallet.").foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connected site")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Disconnect from \(origin.displayString)?",
            isPresented: $isShowingRevokeConfirm,
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive) {
                act(thenDismiss: true) { try await sites.disconnect(origin.key) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The site loses access to the wallet at once. It can ask for a new connection at any time.")
        }
    }

    private func act(thenDismiss: Bool = false, _ body: @escaping () async throws -> Void) {
        Task {
            failure = nil
            do {
                try await body()
                if thenDismiss { dismiss() }
            } catch {
                failure = WalletFailure.text(error)
            }
        }
    }

    private func always(_ site: SiteConnection) -> some View {
        Section {
            if site.signsAlways {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Signatures").font(.callout)
                    Text("Messages and data").font(.caption2).foregroundStyle(.secondary)
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { act { try await sites.stopSigning(origin.key) } }
                }
            }
            ForEach(site.rules, id: \.id) { rule in
                ruleRow(rule).swipeActions {
                    Button("Remove", role: .destructive) { act { try await sites.remove(rule, of: origin.key) } }
                }
            }
        } header: {
            Text("Allowed without asking")
        } footer: {
            Text("For 30 days each. Swipe one to take it back.")
        }
    }

    private var originRow: some View {
        HStack(spacing: 12) {
            FaviconView(host: host, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(origin.displayString)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(origin.schemeDisplayLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private func accountRow(_ site: SiteConnection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(wallet.accounts.first { $0.index == site.walletIndex }?.name ?? "Connected account")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let address = sites.address(of: site) { ExactText(text: Hex.checksummed(address)) }
        }
        .padding(.vertical, 2)
    }

    private func ruleRow(_ rule: SiteConnection.Rule) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(ERC20Selectors.label(for: rule.selector).map(\.capitalized) ?? "Contract call").font(.callout)
            Text("\(rule.to.shortenedHex()) · \(rule.selector) · \(chainStore.chain(id: rule.chainId)?.displayName ?? "Chain \(rule.chainId)")")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 2)
    }

    private static let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()
}
