import SwiftUI

/// Settings → Swarm → Connected sites: every site connected to the Swarm
/// node, or holding a permission-manifest record, one `SwarmSiteSection`
/// each (the rows a page's own sheet shows for that page).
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
                SwarmSiteSection(origin: origin)
            }
        }
        .navigationTitle("Connected sites")
        .navigationBarTitleDisplayMode(.inline)
    }
}
