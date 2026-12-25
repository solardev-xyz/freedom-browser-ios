import SwiftUI

struct TrustShield: View {
    let trust: ENSTrust
    /// Set when the page is a contract-hosted app; adds the app's
    /// network, contract, document hash and source to the sheet.
    var onchain: OnchainAppProvenance? = nil
    /// The site's permissions, listed in the sheet (the shield occupies
    /// the slot the permission indicator would otherwise use).
    var permissions: SitePermissionContext? = nil
    /// The host the page loaded from, for the sheet's ad-blocking switch
    /// (an ENS page loads as `bzz://name.eth`, an onchain app as
    /// `web3://<address>.eip155-<chain>`), and the reload after flipping it.
    var adblockHost: String? = nil
    var onReload: (() -> Void)? = nil
    @State private var showingDetails = false

    var body: some View {
        Button { showingDetails = true } label: {
            Image(systemName: trust.shieldSymbol)
                .font(.system(size: 18))
                .foregroundStyle(trust.shieldColor)
                .frame(width: 28, height: 28)
        }
        .sheet(isPresented: $showingDetails) {
            TrustDetailsSheet(
                trust: trust, onchain: onchain, permissions: permissions,
                adblockHost: adblockHost, onReload: onReload
            )
        }
        #if DEBUG
        // FREEDOM_DEBUG_SHOW=site opens the sheet for screenshots.
        .task {
            if ProcessInfo.processInfo.environment["FREEDOM_DEBUG_SHOW"] == "site" {
                try? await Task.sleep(for: .seconds(2))
                showingDetails = true
            }
        }
        #endif
    }
}

private struct TrustDetailsSheet: View {
    let trust: ENSTrust
    var onchain: OnchainAppProvenance? = nil
    var permissions: SitePermissionContext? = nil
    var adblockHost: String? = nil
    var onReload: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section { levelHeader }

                if let onchain {
                    Section("Onchain app") {
                        LabeledContent("Network", value: "\(onchain.networkName) (chain \(onchain.app.chainID))")
                        LabeledContent("Contract") {
                            Text(onchain.app.address).font(.caption).monospaced()
                                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        }
                        LabeledContent("Loaded from", value: onchain.source)
                        LabeledContent("HTML hash") {
                            Text(onchain.htmlHash).font(.caption).monospaced()
                                .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }

                if isMyotis {
                    Section("Light Client") {
                        LabeledContent("Runs on", value: "this device")
                        if let block = trust.block, block.number > 0 {
                            LabeledContent("Read at block") {
                                Text("\(block.number)").monospacedDigit()
                            }
                        }
                    }
                } else if isColibri {
                    Section("Prover") {
                        ForEach(trust.queried, id: \.self) { hostRow($0) }
                    }
                } else if trust.system == .tezos {
                    // Its servers are asked for the whole record, and what
                    // counts is that they mean the same.
                    blockSection
                    Section("Tezos servers") {
                        LabeledContent("Answered", value: "\(trust.k)")
                        LabeledContent("Agree on the record", value: "\(trust.m)")
                    }
                    Section("Agreed (\(trust.agreed.count))") {
                        ForEach(trust.agreed, id: \.self) { hostRow($0) }
                    }
                } else if isDirect {
                    Section("Endpoint") {
                        ForEach(trust.agreed, id: \.self) { hostRow($0) }
                    }
                    if trust.k > 1 {
                        Section("Agreement attempted (\(trust.m) of \(trust.k))") {
                            ForEach(trust.queried, id: \.self) { hostRow($0) }
                        }
                    }
                    if !trust.dissented.isEmpty {
                        Section("Disagreed (\(trust.dissented.count))") {
                            ForEach(trust.dissented, id: \.self) { hostRow($0) }
                        }
                    }
                } else {
                    blockSection

                    Section("Quorum") {
                        LabeledContent("Providers queried", value: "\(trust.k)")
                        LabeledContent("Required agreement", value: "\(trust.m)")
                    }

                    if !trust.agreed.isEmpty {
                        Section("Agreed (\(trust.agreed.count))") {
                            ForEach(trust.agreed, id: \.self) { hostRow($0) }
                        }
                    }
                    if !trust.dissented.isEmpty {
                        Section("Dissented (\(trust.dissented.count))") {
                            ForEach(trust.dissented, id: \.self) { hostRow($0) }
                        }
                    }
                    if let silent = silentProviders, !silent.isEmpty {
                        Section("No response (\(silent.count))") {
                            ForEach(silent, id: \.self) { hostRow($0) }
                        }
                    }
                }

                // After the whole verification story: the same per-site
                // controls as the site-settings sheet on ordinary web pages.
                if let adblockHost, let onReload {
                    SiteAdblockSection(host: adblockHost, onReload: onReload)
                }
                if let permissions {
                    SiteAccessSections(permissions: permissions)
                }
            }
            .navigationTitle("Trust")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var isColibri: Bool { trust.method == .colibri }
    private var isMyotis: Bool { trust.method == .myotis }
    private var isDirect: Bool { trust.method == .direct }

    private var levelHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: trust.shieldSymbol)
                .font(.largeTitle)
                .foregroundStyle(trust.shieldColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var blockSection: some View {
        if let block = trust.block {
            Section("Pinned Block") {
                HStack {
                    Text("Number")
                    Spacer()
                    Text("\(block.number)").monospacedDigit()
                }
                HStack {
                    Text("Hash")
                    Spacer()
                    Text(Self.truncated(block.hash))
                        .font(.caption).monospaced()
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func hostRow(_ host: String) -> some View {
        Text(host).font(.caption).monospaced().textSelection(.enabled)
    }

    private var title: String {
        if isMyotis, trust.level == .verified { return "Verified peer-to-peer" }
        if isColibri, trust.level == .verified { return "Cryptographically verified" }
        return trust.level.displayName
    }

    private var summary: String {
        if trust.system == .tezos, trust.level == .verified {
            return "\(trust.m) of \(trust.k) successful lookups agreed on the record."
        }
        if onchain != nil {
            switch trust.level {
            case .verified where isMyotis:
                return "The app's code was read from contract storage by this device's embedded light client — Merkle-proven against beacon-chain finality."
            case .verified:
                return "The app's code was read from contract storage under a sync-committee proof, not trusted from an RPC's word."
            case .unverified where !trust.dissented.isEmpty:
                return "Endpoints disagreed about the app's code. These bytes come from one of them and are not trusted."
            case .unverified:
                return "The app's code came from one public RPC endpoint and was not cross-checked. You chose to run these exact bytes for this session."
            case .userConfigured:
                return "The app's code came from your own configured endpoint — single-source trust, by your choice."
            case .conflict:
                break
            }
        }
        if isDirect {
            switch trust.level {
            case .userConfigured:
                return "Answered by your configured endpoint — single-source trust."
            case .unverified where !trust.dissented.isEmpty:
                return "Endpoints disagreed. This answer is one endpoint's word and is not trusted."
            case .unverified:
                return "Answered by one public RPC endpoint without cross-checking."
            case .verified, .conflict:
                break
            }
        }
        if isMyotis, trust.level == .verified {
            return "Resolved by this device's embedded Ethereum light client from proven state, with no RPC provider or prover in the loop. The block is attested by Ethereum's validators, not yet final."
        }
        if isColibri {
            switch trust.level {
            case .verified:
                return "Proven against the Ethereum sync committee — the answer is checked against consensus itself, not just cross-checked between RPCs."
            default:
                // Colibri only ever mints `.verified`; a non-verified level
                // here means the quorum fallback produced the result.
                break
            }
        }
        switch trust.level {
        case .verified:
            return "\(trust.agreed.count) of \(trust.queried.count) providers returned identical bytes at a corroborated block."
        case .userConfigured:
            return "Resolved via your configured RPC endpoint — single-source trust."
        case .unverified:
            return "Only one provider responded. The answer is not cross-checked against others."
        case .conflict:
            return "Providers disagreed on the contenthash. Do not trust this answer."
        }
    }

    private static func truncated(_ hash: String) -> String {
        // Keep enough prefix to eyeball-distinguish, suffix for checksum sanity.
        guard hash.count > 20 else { return hash }
        return String(hash.prefix(10)) + "…" + String(hash.suffix(6))
    }

    /// Providers queried but not listed as agreed or dissented — either
    /// timed out or errored mid-wave. Shown so the user can see which
    /// provider was silent rather than which actively disagreed.
    private var silentProviders: [String]? {
        let accounted = Set(trust.agreed).union(trust.dissented)
        let silent = trust.queried.filter { !accounted.contains($0) }
        return silent.isEmpty ? nil : silent
    }
}

private extension ENSTrust {
    /// Proof-backed verification (Myotis, Colibri) gets a distinct `seal`
    /// glyph, visually separate from the `shield` of M-of-K quorum
    /// agreement.
    var shieldSymbol: String {
        if method == .myotis, level == .verified { return "checkmark.seal.fill" }
        if method == .colibri, level == .verified { return "checkmark.seal.fill" }
        switch level {
        case .verified: return "checkmark.shield.fill"
        case .userConfigured: return "shield.fill"
        case .unverified: return "exclamationmark.shield.fill"
        case .conflict: return "xmark.shield.fill"
        }
    }

    var shieldColor: Color {
        switch level {
        case .verified: return .green
        case .userConfigured: return .blue
        case .unverified: return .orange
        case .conflict: return .red
        }
    }
}
