import SwiftUI

/// Full-webArea takeover shown in place of the webview when a navigation
/// is gated. Three shapes:
///  - unverified: single-source resolution with blockUnverifiedEns on →
///    "Continue once" + "Go back". One-shot opt-in, not remembered.
///  - conflict: providers disagreed on the contenthash → "Go back" only.
///  - anchorDisagreement: providers disagreed on the block hash → "Go back" only.
struct ENSInterstitial: View {
    let gate: BrowserTab.Gate
    let tab: BrowserTab

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                address
                explanation
                details
                actions
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(.systemBackground))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: headerSymbol)
                .font(.system(size: 44))
                .foregroundStyle(headerColor)
            Text(headerTitle).font(.title2).bold()
        }
    }

    /// What the question is about, in full: the address bar may be too short
    /// for it.
    @ViewBuilder private var address: some View {
        if let url = tab.addressURL {
            Text(url.hostOrAbsolute)
                .font(.headline.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var explanation: some View {
        Text(explanationText)
            .font(.body)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var details: some View {
        switch gate {
        case .unverifiedUntrusted(_, let trust):
            TrustSummary(trust: trust)
        case .conflict(let groups, let trust):
            ConflictGroups(groups: groups, trust: trust)
        case .anchorDisagreement(let largest, let total, let threshold):
            AnchorDetails(largest: largest, total: total, threshold: threshold)
        case .unverifiedOnchain(let document, _):
            OnchainSummary(provenance: document.provenance)
        case .conflictOnchain(let document, _):
            OnchainSummary(provenance: document.provenance, showDissent: true)
        case .codecMismatch(let name, _, let requested, let resolved):
            CodecMismatchDetails(name: name, requested: requested, resolved: resolved)
        }
    }

    private var canContinue: Bool {
        switch gate {
        case .unverifiedUntrusted, .unverifiedOnchain, .codecMismatch: true
        case .conflict, .anchorDisagreement, .conflictOnchain: false
        }
    }

    private var continueLabel: (text: String, symbol: String) {
        if case .codecMismatch(_, _, _, let resolved) = gate {
            return ("Open on \(resolved.scheme)://", "arrow.triangle.swap")
        }
        return ("Continue once", "arrow.forward")
    }

    private var canRetry: Bool {
        if case .conflictOnchain = gate { return true }
        return false
    }

    private var actions: some View {
        VStack(spacing: 12) {
            if canContinue {
                Button { tab.continuePastGate() } label: {
                    Label(continueLabel.text, systemImage: continueLabel.symbol)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            if canRetry {
                Button { tab.retryGatedNavigation() } label: {
                    Label("Try again", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            Button { tab.dismissGate() } label: {
                Text("Go back").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Copy

    private var headerSymbol: String {
        switch gate {
        case .unverifiedUntrusted, .unverifiedOnchain: "exclamationmark.shield.fill"
        case .conflict, .anchorDisagreement, .conflictOnchain: "xmark.shield.fill"
        case .codecMismatch: "arrow.triangle.swap"
        }
    }

    private var headerColor: Color {
        switch gate {
        case .unverifiedUntrusted, .unverifiedOnchain, .codecMismatch: .orange
        case .conflict, .anchorDisagreement, .conflictOnchain: .red
        }
    }

    private var headerTitle: String {
        switch gate {
        case .unverifiedUntrusted: "Unverified resolution"
        case .conflict: "Providers disagreed"
        case .anchorDisagreement: "Block-hash disagreement"
        case .unverifiedOnchain: "Onchain app not independently verified"
        case .conflictOnchain: "RPC endpoints disagreed about this app"
        case .codecMismatch(_, _, let requested, let resolved): "Resolves to \(resolved.scheme), not \(requested.scheme)"
        }
    }

    private var explanationText: String {
        switch gate {
        case .unverifiedUntrusted:
            "Only one Ethereum provider answered. The contenthash couldn't be cross-checked against other providers, so a misbehaving RPC could steer you to content of its choosing."
        case .conflict:
            "Providers returned different contenthashes for this name. One or more of them is lying — or an honest chain fork is in progress. Do not continue."
        case .anchorDisagreement:
            "Providers returned different block hashes at the corroboration anchor. A provider is serving a stale or forged chain state. Do not continue."
        case .unverifiedOnchain:
            "Freedom fetched this app's code through one public RPC endpoint, but could not verify the answer against chain consensus. The app has not run yet. Continue once runs exactly these bytes for this session; if the contract returns different code later, Freedom will warn you again."
        case .conflictOnchain:
            "The RPC endpoints Freedom asked returned different code for this contract and no verified source could settle it. One of them may be lying, or the chain is reorganizing. The app has not run. Try again in a moment, or check the endpoints under Settings → Chains."
        case .codecMismatch(let name, _, let requested, let resolved):
            "You asked for \(name) over \(requested.scheme)://, but its contenthash points to \(resolved.scheme) content. Freedom doesn't switch transports behind your back; open it on \(resolved.scheme):// if that's what you meant."
        }
    }
}

private struct OnchainSummary: View {
    let provenance: OnchainAppProvenance
    var showDissent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            detailsHeader
            if showDissent {
                LabeledContent("Answered", value: provenance.trust.agreed.joined(separator: ", "))
                    .font(.caption)
                LabeledContent("Disagreed", value: provenance.trust.dissented.joined(separator: ", "))
                    .font(.caption)
            }
            LabeledContent("Network", value: "\(provenance.networkName) (chain \(provenance.app.chainID))")
                .font(.caption)
            LabeledContent("Contract") {
                Text(provenance.app.address).font(.caption.monospaced()).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(.caption)
            LabeledContent("Fetched from", value: provenance.source)
                .font(.caption)
            LabeledContent("HTML hash") {
                Text(provenance.htmlHash).font(.caption.monospaced()).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(.caption)
        }
    }
}

private struct CodecMismatchDetails: View {
    let name: String
    let requested: ENSContentCodec
    let resolved: ENSContentCodec

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            detailsHeader
            LabeledContent("Name", value: name).font(.caption)
            LabeledContent("Requested", value: "\(requested.scheme)://").font(.caption)
            LabeledContent("Resolved", value: "\(resolved.scheme)://").font(.caption)
        }
    }
}

private struct TrustSummary: View {
    let trust: ENSTrust

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            detailsHeader
            LabeledContent("Responded", value: trust.agreed.first ?? "—")
                .font(.caption)
            BlockRow(trust: trust)
        }
    }
}

private struct BlockRow: View {
    let trust: ENSTrust

    var body: some View {
        if let block = trust.block {
            LabeledContent("Block", value: String(block.number)).font(.caption)
        }
    }
}

private struct ConflictGroups: View {
    let groups: [ENSConflictGroup]
    let trust: ENSTrust

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            groupsHeader
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 4) {
                    Text(labelFor(group))
                        .font(.caption).bold()
                        .foregroundStyle(group.resolvedData == nil ? .secondary : .primary)
                    ForEach(group.hosts, id: \.self) { host in
                        Text(host).font(.caption).monospaced().foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            BlockRow(trust: trust)
        }
    }

    private func labelFor(_ group: ENSConflictGroup) -> String {
        if let value = group.value { return value }
        if let reason = group.reason {
            switch reason {
            case .noResolver: return "No resolver registered"
            case .noContenthash: return "Resolver failed (e.g. CCIP gateway)"
            case .emptyContenthash: return "Contenthash empty"
            case .ccipDisabled: return "Needs CCIP-Read (disabled)"
            case .emptyAddress: return "No address record"
            }
        }
        guard let bytes = group.resolvedData else { return "Unknown response" }
        let preview = bytes.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "Contenthash 0x\(preview)…"
    }
}

private struct AnchorDetails: View {
    let largest: Int
    let total: Int
    let threshold: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            detailsHeader
            LabeledContent("Largest agreeing bucket", value: "\(largest) / \(total)")
                .font(.caption)
            LabeledContent("Threshold required", value: "\(threshold)")
                .font(.caption)
        }
    }
}

private var detailsHeader: some View {
    Text("Details")
        .font(.caption).foregroundStyle(.secondary).textCase(.uppercase)
}

private var groupsHeader: some View {
    Text("What each provider said")
        .font(.caption).foregroundStyle(.secondary).textCase(.uppercase)
}
