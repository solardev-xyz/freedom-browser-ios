import SwiftUI

/// One site's Swarm access, as a list section: since when it is connected,
/// what it may do without asking (each of which can be taken back), what its
/// manifest lists, and Disconnect. Its identity and its feeds stay, so
/// connecting again finds them.
///
/// The same rows appear in Settings → Swarm → Connected sites (one section
/// per site, headed by the site) and in the page's own sheet (headed
/// "Swarm", after the site's browser permissions).
@MainActor
struct SwarmSiteSection: View {
    enum Placement { case connectedSites, pageSheet }

    let site: SwarmSite
    var placement: Placement = .connectedSites

    @Environment(SwarmSites.self) private var sites
    @State private var manifest: SiteManifest?
    @State private var failure: String?

    var body: some View {
        Section {
            LabeledContent("Connected since", value: site.connected.formatted(date: .abbreviated, time: .omitted))
            ForEach(SwarmSite.Rule.allCases.filter(site.has), id: \.self) { rule in
                allowed(
                    Self.title(of: rule),
                    note: site.isForAnotherKey(rule) ? "Only with another key than it has now, so it asks" : nil
                ) { try await sites.stop(rule, of: site.origin) }
            }
            if site.mayMessage {
                allowed("Send and get messages") { try await sites.stopMessages(site.origin) }
            }
            if site.mayAskForStorage {
                allowed("Know of your storage") { try await sites.stopStorage(site.origin) }
            }
            ForEach(site.publishers, id: \.self) { publisher in
                allowed("Open what \(publisher.shortenedHex()) shares") { try await sites.forget(publisher, of: site.origin) }
            }
            if site.paidBatches > 0 {
                LabeledContent("Storage it paid for", value: site.paidBatches == 1 ? "1 batch" : "\(site.paidBatches) batches")
            }
            ForEach(manifest?.capabilities ?? [], id: \.name) { capability in
                listed(capability.name, isManaged: capability.decision == .managed)
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
            Button("Disconnect", role: .destructive) { act { try await sites.disconnect(site.origin) } }
        } header: {
            header
        } footer: {
            footer
        }
        .task(id: site) { manifest = try? await sites.manifest(of: site.origin) }
    }

    @ViewBuilder private var header: some View {
        let name = manifest?.app?.name
        switch placement {
        case .connectedSites:
            VStack(alignment: .leading, spacing: 2) {
                Text(name ?? site.origin)
                if name != nil { Text(site.origin).font(.caption2).textCase(nil) }
            }
        case .pageSheet:
            // The sheet is already about this page: name the app only
            // when its manifest gives one.
            Text(name.map { "Swarm · \($0)" } ?? "Swarm")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if placement == .pageSheet {
                Text("Disconnecting stops this site from using your Swarm node. Its feeds and identity stay, so connecting again finds them.")
            }
            if let last = manifest?.last {
                Text("Last manifest decision: \(last.decision == .managed ? "allow all" : "ask each time") · \(last.at.formatted(date: .abbreviated, time: .shortened))")
            }
        }
    }

    private static func title(of rule: SwarmSite.Rule) -> String {
        switch rule {
        case .publish: "Publish without asking"
        case .feeds: "Write feeds without asking"
        case .signing: "Sign without asking"
        case .messaging: "Send messages without asking"
        case .storage: "Sign in and update storage without asking"
        }
    }

    /// Switched off, the site has to ask again.
    private func allowed(_ title: String, note: String? = nil, stop: @escaping () async throws -> Void) -> some View {
        Toggle(isOn: Binding(get: { true }, set: { if !$0 { act(stop) } })) {
            Text(title)
            if let note { Text(note) }
        }
    }

    private func listed(_ capability: String, isManaged: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(of: capability))
                Text(isManaged ? "Allowed by the app's manifest" : "Individual approvals")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isManaged {
                Button("Ask each time") { act { try await sites.askEachTime(for: capability, of: site.origin) } }
                    .font(.caption)
                    .buttonStyle(.bordered)
            }
        }
    }

    /// The engine's words for them, which it says only while it asks.
    private static func title(of capability: String) -> String {
        switch capability {
        case "publish": "Publish content"
        case "feeds": "Manage feeds"
        case "signing": "Sign Swarm content"
        case "messaging": "Send and receive messages"
        case "storage": "Provide storage"
        default: capability
        }
    }

    private func act(_ body: @escaping () async throws -> Void) {
        failure = nil
        Task { do { try await body() } catch { failure = WalletFailure.text(error) } }
    }
}
