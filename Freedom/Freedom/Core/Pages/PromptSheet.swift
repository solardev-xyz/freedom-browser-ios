import SwiftUI

/// A question about what a page asked for, over the page. Whoever shows it
/// takes a sheet that is swiped away for a no.
struct PromptSheet: View {
    let prompt: CorePrompt

    var body: some View {
        switch prompt.kind {
        case .connect(let view): ConnectPrompt(prompt: prompt, view: view)
        case .sign(let view): SignPrompt(prompt: prompt, view: view)
        case .send(let view): SendPrompt(prompt: prompt, view: view)
        case .unlock: UnlockPrompt(prompt: prompt)
        case .swarm(let question): SwarmPrompt(prompt: prompt, question: question)
        case .radicle(let question): RadiclePrompt(prompt: prompt, question: question)
        }
    }
}

/// Who asks, for what, and a way out.
struct PromptForm<Content: View>: View {
    let prompt: CorePrompt
    let title: String
    let caption: String
    var no = "Cancel"
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PromptSite(site: prompt.site, caption: caption)
                    content
                }
                .padding(20)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(no) { prompt.decide(.rejected) }
                }
            }
        }
    }
}

private struct PromptSite: View {
    let site: SiteIdentity
    let caption: String

    var body: some View {
        switch site {
        case .page(let origin): ApprovalOriginStrip(origin: origin, caption: caption)
        case .pairedBrowser:
            VStack(alignment: .leading, spacing: 4) {
                Text(caption).font(.caption).foregroundStyle(.secondary)
                Label("Your paired computer", systemImage: "laptopcomputer").font(.headline)
                Text("Look there for the website that asks for it.").font(.caption).foregroundStyle(.secondary)
            }
            .promptCard()
        }
    }
}

/// What can only be agreed to with an open wallet.
struct WithOpenWallet<Content: View>: View {
    @Environment(PhoneWallet.self) private var wallet
    @ViewBuilder let content: Content

    var body: some View {
        switch wallet.state {
        case .unlocked: content
        case .locked: UnlockStrip()
        case .none:
            PromptNote("Set up a wallet first, then try again.", systemImage: "exclamationmark.circle")
        case .unknown: PromptNote("Your wallet can't be read right now.", systemImage: "exclamationmark.circle")
        }
    }
}

private struct UnlockStrip: View {
    @Environment(PhoneWallet.self) private var wallet
    @State private var isUnlocking = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Wallet is locked", systemImage: "lock.fill")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            PrimaryActionButton(title: "Unlock to continue", systemImage: "faceid", isWorking: isUnlocking) {
                Task { await unlock() }
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
    }

    private func unlock() async {
        isUnlocking = true
        failure = nil
        do {
            try await wallet.unlock()
        } catch {
            failure = wallet.hasLostItsKey
                ? "The wallet's key isn't on this phone any more. Open your wallet to bring it back."
                : error.localizedDescription
        }
        isUnlocking = false
    }
}

/// The site may already have what it asked for. The wallet only has to be
/// open.
private struct UnlockPrompt: View {
    @Environment(PhoneWallet.self) private var wallet
    let prompt: CorePrompt

    var body: some View {
        PromptForm(prompt: prompt, title: "Unlock wallet", caption: "This needs your wallet") {
            WithOpenWallet { ProgressView() }
        }
        .onChange(of: wallet.state, initial: true) { _, state in
            if state == .unlocked { prompt.decide(.approved([:])) }
        }
    }
}

// MARK: - Parts

struct PromptNote: View {
    let text: String
    let systemImage: String
    var isWarning = false

    init(_ text: String, systemImage: String, isWarning: Bool = false) {
        (self.text, self.systemImage, self.isWarning) = (text, systemImage, isWarning)
    }

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(isWarning ? Color.orange : .secondary)
            .promptCard()
    }
}

/// Text a site has written, whole, in a card of its own that scrolls.
struct PromptText: View {
    let text: String
    var isCode = true

    var body: some View {
        // So that a long one doesn't push the buttons off the screen.
        ExactText(text: text, style: isCode ? .caption2 : .body, isCode: isCode, maxHeight: 280).promptCard()
    }
}

/// Text that is shown as it is. `Text` puts a hyphen where it breaks a long
/// word, and in an address that reads as a part of it.
struct ExactText: UIViewRepresentable {
    let text: String
    var style = UIFont.TextStyle.footnote
    var isCode = true
    var color = UIColor.label
    var maxHeight = CGFloat.greatestFiniteMagnitude

    func makeUIView(context _: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textLayoutManager?.usesHyphenation = false
        view.adjustsFontForContentSizeCategory = true
        return view
    }

    func updateUIView(_ view: UITextView, context _: Context) {
        let size = UIFont.preferredFont(
            forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
        ).pointSize
        view.font = UIFontMetrics(forTextStyle: style).scaledFont(
            for: isCode ? .monospacedSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size)
        )
        view.textColor = color
        if view.text != text { view.text = text }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context _: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width < .infinity else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        uiView.isScrollEnabled = height > maxHeight
        return CGSize(width: width, height: min(height, maxHeight))
    }
}

extension View {
    func promptCard() -> some View {
        padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
