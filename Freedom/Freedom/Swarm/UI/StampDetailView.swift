import SwiftUI

/// Per-batch detail view. Pushed when the user taps a `StampCard` in
/// `StampsView`. Surfaces the full batch metadata plus an "Extend"
/// entry point to `StampExtendView`. Reads its batch from
/// `stampService.batch(id:)` so a successful extend (which calls
/// `refreshStamps`) propagates here without re-pushing.
@MainActor
struct StampDetailView: View {
    let batchID: String
    @Environment(StampService.self) private var stampService
    @Environment(SwarmPublisher.self) private var publisher
    /// The site that paid for it.
    @State private var payer: String?
    @State private var isPayerKnown = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let batch = stampService.batch(id: batchID) {
                    metadataCard(batch)
                    if let warning = siteExpiryWarning(batch) {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    extendLink(batch)
                } else {
                    Text("Stamp no longer present.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
        }
        .navigationTitle("Stamp")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let payer = try? await publisher.payer(ofBatch: batchID) as String? else { return }
            (self.payer, isPayerKnown) = (payer, true)
        }
    }

    private func metadataCard(_ batch: PostageBatch) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                StampStatusBadge(usable: batch.usable, propagating: batch.propagating)
                Spacer()
                if let label = batch.label, !label.isEmpty {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                }
            }
            metadataRow("Batch ID", value: batch.batchID,
                        font: .system(.caption2, design: .monospaced))
            // SWIP storage extension: a site may have paid for it.
            if isPayerKnown { metadataRow("Paid by", value: payer.map(Self.siteLabel) ?? "Your node wallet") }
            metadataRow("Size", value: StampFormatting.bytes(batch.effectiveBytes))
            metadataRow("Used", value: "\(batch.usagePercent)%")
            metadataRow("Time remaining", value: StampFormatting.ttl(batch.ttlSeconds))
            metadataRow("Depth", value: "\(batch.depth)")
            metadataRow("Mutable", value: batch.isMutable ? "Yes" : "No")
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// A site's batch that runs out within a week: the content on it goes
    /// with it unless the site renews it (SWIP storage §"Expiry").
    private func siteExpiryWarning(_ batch: PostageBatch) -> String? {
        guard let site = payer,
              batch.ttlSeconds > 0, batch.ttlSeconds < 7 * 86_400 else { return nil }
        return "This storage runs out in \(StampFormatting.ttl(batch.ttlSeconds)) unless \(Self.siteLabel(site)) renews it. Check your subscription there."
    }

    /// A site as the storage screens name it: a web origin's host, a
    /// content root shortened, names whole (desktop `siteLabel`).
    static func siteLabel(_ origin: String) -> String {
        if let url = URL(string: origin), let scheme = url.scheme, ["https", "http"].contains(scheme),
           let host = url.host {
            return host
        }
        if let range = origin.range(of: "://") {
            let root = origin[range.upperBound...]
            if root.count > 20 {
                return "\(origin[..<range.upperBound])\(root.prefix(8))…\(root.suffix(8))"
            }
        }
        return origin
    }

    private func extendLink(_ batch: PostageBatch) -> some View {
        NavigationLink {
            StampExtendView(batchID: batch.batchID)
        } label: {
            Label("Extend stamp", systemImage: "arrow.up.circle")
        }
        .buttonStyle(PrimaryActionStyle())
        .disabled(!batch.usable)
    }

    private func metadataRow(
        _ label: String, value: String, font: Font = .callout
    ) -> some View {
        HStack(alignment: .top) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(font)
                .multilineTextAlignment(.trailing)
        }
    }
}
