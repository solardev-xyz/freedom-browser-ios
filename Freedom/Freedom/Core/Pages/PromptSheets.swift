import SwiftUI

/// Shows the question that is open now.
struct PromptSheets: ViewModifier {
    let prompt: CorePrompt?
    /// Another sheet may have to make room.
    var opens: () -> Void = {}

    @State private var shown: CorePrompt?
    /// SwiftUI drops a sheet that opens while the one before it still goes
    /// away, and a paired computer asks one thing right after the other.
    @State private var isLeaving = false

    func body(content: Content) -> some View {
        content
            .sheet(item: item, onDismiss: {
                isLeaving = false
                show()
            }) { PromptSheet(prompt: $0) }
            .onChange(of: prompt?.id, initial: true) { show() }
    }

    private var item: Binding<CorePrompt?> {
        Binding(
            get: { shown },
            set: { next in
                guard next == nil, let shown else { return }
                // Swiped away.
                shown.decide(.rejected)
                (self.shown, isLeaving) = (nil, true)
            }
        )
    }

    private func show() {
        if let shown, shown.id != prompt?.id { (self.shown, isLeaving) = (nil, true) }
        guard shown == nil, !isLeaving, let prompt, !prompt.isDecided else { return }
        opens()
        shown = prompt
    }
}
