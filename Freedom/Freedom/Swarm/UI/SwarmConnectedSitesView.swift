import SwiftUI

/// Settings → Swarm → Connected sites: every site that may use the Swarm
/// node, one `SwarmSiteSection` each (the rows a page's own sheet shows for
/// that page).
@MainActor
struct SwarmConnectedSitesView: View {
    @Environment(SwarmSites.self) private var sites

    var body: some View {
        List {
            if sites.all.isEmpty {
                ContentUnavailableView(
                    "No connected sites",
                    systemImage: "link",
                    description: Text("Sites you connect to your Swarm node appear here.")
                )
            }
            ForEach(sites.all) { SwarmSiteSection(site: $0) }
        }
        .navigationTitle("Connected sites")
        .navigationBarTitleDisplayMode(.inline)
    }
}
