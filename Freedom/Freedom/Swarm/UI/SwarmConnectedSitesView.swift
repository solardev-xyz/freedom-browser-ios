import SwiftUI

/// Settings → Swarm → Connected sites: every site connected to the Swarm
/// node, or holding a permission-manifest record. Per site, the
/// auto-approvals it holds (each one can be switched off, SWIP
/// §"Auto-Approve": "The user MUST be able to revoke auto-approve at any
/// time"), what its manifest declared and the user's answer per
/// capability (desktop's "Declared by app"), and Disconnect, which
/// revokes the connection, every tier grant and auto-approval and sends
/// `disconnect` to the site's open pages. Publisher identities and feed
/// records stay, so reconnecting finds them again.
@MainActor
struct SwarmConnectedSitesView: View {
    @Environment(SwarmPermissionStore.self) private var permissionStore
    @Environment(SwarmManifestStore.self) private var manifestStore

    var body: some View {
        // Flags are SwiftData fetches, not observed: re-read on any change.
        let _ = permissionStore.revision
        let origins = Set(permissionStore.connectedOriginKeys).union(manifestStore.origins).sorted()
        List {
            if origins.isEmpty {
                ContentUnavailableView(
                    "No connected sites",
                    systemImage: "link",
                    description: Text("Sites you connect to your Swarm node appear here.")
                )
            }
            ForEach(origins, id: \.self) { origin in
                section(origin: origin)
            }
        }
        .navigationTitle("Connected sites")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section(origin: String) -> some View {
        let record = manifestStore.record(for: origin)
        let connected = permissionStore.isConnected(origin)
        return Section {
            if connected {
                toggle("Publish without asking",
                       isOn: permissionStore.isAutoApprovePublish(origin: origin)) {
                    permissionStore.setAutoApprovePublish(origin: origin, enabled: $0)
                }
                if permissionStore.hasFeedGrant(origin) {
                    toggle("Write feeds without asking",
                           isOn: permissionStore.isAutoApproveFeeds(origin: origin)) {
                        permissionStore.setAutoApproveFeeds(origin: origin, enabled: $0)
                    }
                    toggle("Sign without asking",
                           isOn: permissionStore.isAutoApproveSigning(origin: origin)) {
                        permissionStore.setAutoApproveSigning(origin: origin, enabled: $0)
                    }
                }
                if permissionStore.hasMessagingGrant(origin) {
                    toggle("Send messages without asking",
                           isOn: permissionStore.isAutoApproveMessaging(origin: origin)) {
                        permissionStore.setAutoApproveMessaging(origin: origin, enabled: $0)
                    }
                }
            }
            if let record {
                ForEach(record.acknowledgedCapabilities, id: \.capability) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.capability.label)
                            Text(entry.acknowledgement.decision == .managed
                                 ? "Allowed by the app's manifest" : "Individual approvals")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if entry.acknowledgement.decision == .managed {
                            Button("Ask each time") {
                                manifestStore.useIndividual(origin: origin, capability: entry.capability)
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        }
                    }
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
            VStack(alignment: .leading, spacing: 2) {
                Text(record?.app?.name ?? origin)
                if record?.app?.name != nil {
                    Text(origin).font(.caption2).textCase(nil)
                }
            }
        } footer: {
            if let receipt = record?.receipts.last {
                Text("Last manifest decision: \(receipt.outcome == .managed ? "allow all" : "ask each time") · \(receipt.decidedAt.formatted(date: .abbreviated, time: .shortened))")
            }
        }
    }

    private func toggle(_ title: String, isOn: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { isOn }, set: set))
    }
}
