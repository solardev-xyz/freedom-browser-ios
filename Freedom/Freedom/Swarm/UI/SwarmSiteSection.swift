import SwiftUI

/// One site's Swarm access, as a list section: since when it is
/// connected, the auto-approvals it holds (each one can be switched off,
/// SWIP §"Auto-Approve": "The user MUST be able to revoke auto-approve at
/// any time"), what its manifest declared and the user's answer per
/// capability (desktop's "Declared by app"), and Disconnect, which
/// revokes the connection, every tier grant and auto-approval and sends
/// `disconnect` to the site's open pages. Publisher identities and feed
/// records stay, so reconnecting finds them again.
///
/// The same rows appear in Settings → Swarm → Connected sites (one
/// section per site, headed by the site) and in the page's own sheet
/// (headed "Swarm", after the site's browser permissions).
@MainActor
struct SwarmSiteSection: View {
    enum Placement { case connectedSites, pageSheet }

    let origin: String
    var placement: Placement = .connectedSites

    @Environment(SwarmPermissionStore.self) private var permissionStore
    @Environment(SwarmManifestStore.self) private var manifestStore
    @Environment(SwarmStorageClaimStore.self) private var storageClaims

    /// True when `origin` is connected or holds a manifest record: the
    /// section has something to show.
    static func hasContent(
        origin: String, permissionStore: SwarmPermissionStore, manifestStore: SwarmManifestStore
    ) -> Bool {
        // Flags are SwiftData fetches, not observed: read the revision so
        // a view calling this re-renders on any change.
        _ = permissionStore.revision
        return permissionStore.isConnected(origin) || manifestStore.record(for: origin) != nil
    }

    var body: some View {
        let _ = permissionStore.revision
        let record = manifestStore.record(for: origin)
        let connected = permissionStore.isConnected(origin)
        Section {
            if let since = permissionStore.connectedAt(origin) {
                LabeledContent("Connected since", value: since.formatted(date: .abbreviated, time: .omitted))
            } else {
                LabeledContent("Connected", value: "No")
            }
            if connected {
                toggle("Publish without asking", isOn: permissionStore.isAutoApprovePublish(origin: origin)) {
                    permissionStore.setAutoApprovePublish(origin: origin, enabled: $0)
                }
                if permissionStore.hasFeedGrant(origin) {
                    toggle("Write feeds without asking", isOn: permissionStore.isAutoApproveFeeds(origin: origin)) {
                        permissionStore.setAutoApproveFeeds(origin: origin, enabled: $0)
                    }
                    toggle("Sign without asking", isOn: permissionStore.isAutoApproveSigning(origin: origin)) {
                        permissionStore.setAutoApproveSigning(origin: origin, enabled: $0)
                    }
                }
                if permissionStore.hasMessagingGrant(origin) {
                    toggle("Send messages without asking",
                           isOn: permissionStore.isAutoApproveMessaging(origin: origin)) {
                        permissionStore.setAutoApproveMessaging(origin: origin, enabled: $0)
                    }
                }
                if permissionStore.hasStorageGrant(origin) {
                    // Off revokes the storage grant (desktop's per-site
                    // "Storage access" switch); the site asks again.
                    toggle("Storage access", isOn: true) { on in
                        if !on { permissionStore.revokeStorage(origin: origin) }
                    }
                    toggle("Sign in and update storage without asking",
                           isOn: permissionStore.isAutoApproveStorage(origin: origin)) {
                        permissionStore.setAutoApproveStorage(origin: origin, enabled: $0)
                    }
                }
            }
            let added = storageClaims.count(of: origin)
            if added > 0 {
                LabeledContent("Storage it paid for", value: added == 1 ? "1 batch" : "\(added) batches")
            }
            if let record {
                ForEach(record.acknowledgedCapabilities, id: \.capability) { entry in
                    declaredRow(capability: entry.capability, managed: entry.acknowledgement.decision == .managed)
                }
            }
            Button("Disconnect", role: .destructive) {
                if connected {
                    // A user revoke also forgets the manifest record
                    // (`SwarmManifestStore.detachManaged`).
                    permissionStore.revoke(origin: origin)
                } else {
                    manifestStore.disconnect(origin: origin)
                }
            }
        } header: {
            header(appName: record?.app?.name)
        } footer: {
            footer(record: record)
        }
    }

    @ViewBuilder
    private func header(appName: String?) -> some View {
        switch placement {
        case .connectedSites:
            VStack(alignment: .leading, spacing: 2) {
                Text(appName ?? origin)
                if appName != nil {
                    Text(origin).font(.caption2).textCase(nil)
                }
            }
        case .pageSheet:
            // The sheet is already about this page: name the app only
            // when its manifest gives one.
            Text(appName.map { "Swarm · \($0)" } ?? "Swarm")
        }
    }

    @ViewBuilder
    private func footer(record: SwarmManifestRecord?) -> some View {
        let decision = record?.receipts.last.map {
            "Last manifest decision: \($0.outcome == .managed ? "allow all" : "ask each time") · \($0.decidedAt.formatted(date: .abbreviated, time: .shortened))"
        }
        switch placement {
        case .connectedSites:
            if let decision { Text(decision) }
        case .pageSheet:
            VStack(alignment: .leading, spacing: 6) {
                Text("Disconnecting stops this site from using your Swarm node. Its feeds and identity stay, so connecting again finds them.")
                if let decision { Text(decision) }
            }
        }
    }

    private func declaredRow(capability: SwarmManifestCapability, managed: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(capability.label)
                Text(managed ? "Allowed by the app's manifest" : "Individual approvals")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if managed {
                Button("Ask each time") {
                    manifestStore.useIndividual(origin: origin, capability: capability)
                }
                .font(.caption)
                .buttonStyle(.bordered)
            }
        }
    }

    private func toggle(_ title: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: set))
    }
}
