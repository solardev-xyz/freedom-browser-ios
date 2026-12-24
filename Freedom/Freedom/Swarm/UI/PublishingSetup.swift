import SwiftUI

/// Opens the setup when a page wanted to publish and something is missing.
struct PublishingSetup: ViewModifier {
    @Environment(AppCore.self) private var core

    func body(content: Content) -> some View {
        @Bindable var core = core
        content.sheet(isPresented: $core.showsPublishingSetup) {
            NavigationStack {
                PublishSetupView()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { core.showsPublishingSetup = false }
                        }
                    }
            }
            .environment(\.dismissNodesUI, { core.showsPublishingSetup = false })
        }
    }
}
