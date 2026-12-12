import SwiftUI

/// URL bar pill. Idle: tappable host label. Focused: editable TextField
/// with an inline ✕-circle to clear.
///
/// The TextField is always in the view tree (opacity-toggled when idle):
/// `@FocusState.Binding` is a no-op if no focusable view is currently
/// bound, so conditionally rendering the field would mean tap → set
/// focus → nothing focuses since the field doesn't exist yet.
struct URLPill: View {
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    let trust: ENSTrust?
    var onchain: OnchainAppProvenance? = nil
    /// The page's site permissions and Swarm access: in the site-settings
    /// sheet on web pages, sections in the shield's sheet when there is a
    /// shield, or an indicator where the shield sits on other pages that
    /// hold either.
    var permissions: SitePermissionContext? = nil
    /// Private tab: a glyph where the shield sits, and a darker field.
    var isPrivate: Bool = false
    let isLoading: Bool
    let progress: Double
    let displayURL: URL?
    /// Host the page actually loaded from: what ad blocking matches on.
    var siteHost: String? = nil
    /// True while the chrome is in edit mode. Distinct from `isFocused`
    /// because scroll-dismissing the keyboard drops focus but keeps the
    /// edit-mode UI; alignment of the idle host label needs to follow
    /// edit-mode (leading) vs idle (center) regardless of focus state.
    let isEditing: Bool
    let onSubmit: () -> Void
    let onReload: () -> Void
    let onStop: () -> Void

    @Environment(SwarmPermissionStore.self) private var swarmPermissions
    @Environment(SwarmManifestStore.self) private var swarmManifests

    static let placeholder = "Search or enter address"

    /// http(s) pages get the site-settings icon.
    private var webPage: Bool {
        guard let scheme = displayURL?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let trust {
                    TrustShield(
                        trust: trust, onchain: onchain, permissions: permissions,
                        adblockHost: siteHost, onReload: onReload
                    )
                } else if webPage, let host = siteHost ?? displayURL?.host {
                    SiteSettingsButton(host: host, permissions: permissions, isPrivate: isPrivate, onReload: onReload)
                } else if let permissions, !permissions.entries.isEmpty
                            || permissions.swarmOriginWithAccess(
                                permissionStore: swarmPermissions, manifestStore: swarmManifests
                            ) != nil {
                    SitePermissionIndicator(context: permissions)
                } else if isPrivate {
                    Image(systemName: "eye.slash.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Private tab")
                } else {
                    Color.clear
                }
            }
            .frame(width: 28, height: 28)

            TextField(Self.placeholder, text: $text)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                // Safari's address-bar keyboard: a space bar for searches
                // plus "." and the Go key. `.URL` has no space bar, so a
                // multi-word search couldn't be typed at all.
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($isFocused)
                .onSubmit(onSubmit)
                .opacity(isFocused ? 1 : 0)
                .onChange(of: isFocused) { _, focused in
                    if focused { selectAllOnFocus() }
                }
                .overlay {
                    if !isFocused {
                        Button { isFocused = true } label: {
                            idleLabel
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

            if isFocused {
                if !text.isEmpty {
                    Button { text = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Button {
                    isLoading ? onStop() : onReload()
                } label: {
                    Image(systemName: isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(!isLoading && displayURL == nil)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 50)
        .glassPill()
        .overlay(alignment: .bottom) {
            if isLoading, progress > 0, progress < 1 {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .scaleEffect(y: 0.4, anchor: .bottom)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 2)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Select the URL text when focus arrives so the next keystroke
    /// replaces the prefilled URL outright (Safari behavior). The brief
    /// delay lets the underlying `UITextField` finish becoming first
    /// responder — `selectAll(_:)` dispatched too early is a no-op.
    /// Re-checks `isFocused` afterwards so a fast focus handoff
    /// (sheet steals focus) doesn't selectAll the wrong responder.
    private func selectAllOnFocus() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            guard isFocused else { return }
            UIApplication.shared.sendAction(
                #selector(UIResponder.selectAll(_:)),
                to: nil, from: nil, for: nil
            )
        }
    }

    @ViewBuilder private var idleLabel: some View {
        let alignment: Alignment = isEditing ? .leading : .center
        if let url = displayURL {
            Text(url.hostOrAbsolute)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: alignment)
        } else {
            Text(isPrivate ? "Private · " + Self.placeholder : Self.placeholder)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
