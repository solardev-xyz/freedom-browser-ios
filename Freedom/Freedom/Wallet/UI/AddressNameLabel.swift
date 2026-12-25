import SwiftUI

/// The name shown with an address, and how sure it is. The warning matters
/// most: an address can claim any name, and only a lookup of that name says
/// whether it leads back.
struct AddressNameLabel: View {
    let name: AddressName

    var body: some View {
        if let content = name.label {
            HStack(spacing: 4) {
                Text(content.text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(content.isSure ? .primary : .secondary)
                Image(systemName: content.symbol)
                    .font(.caption)
                    .foregroundStyle(content.color)
            }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(content.spoken))
        }
    }
}

extension AddressName {
    struct Label: Equatable {
        let text: String
        let symbol: String
        let color: Color
        var isSure = true
        let spoken: String
    }

    /// Nil for no name.
    var label: Label? {
        switch self {
        case .none:
            return nil
        case .claimed(let name):
            return Label(
                text: name ?? "unverified primary name", symbol: "exclamationmark.triangle.fill", color: .orange,
                isSure: false, spoken: "Unverified primary name claim: \(name ?? "unknown")"
            )
        case .primary(let name, let level):
            return Label(name, level, what: "primary name")
        case .entered(let name, let level):
            return Label(name, level, what: "name")
        }
    }
}

private extension AddressName.Label {
    /// The seal is for what was verified, never for one server's word, not
    /// even that of the user's own.
    init(_ name: String, _ level: ENSTrustLevel, what: String) {
        switch level {
        case .verified:
            self.init(text: name, symbol: "checkmark.seal.fill", color: .green, spoken: "\(name), verified \(what)")
        case .userConfigured:
            self.init(text: name, symbol: "shield.fill", color: .blue, spoken: "\(name), \(what) according to your own server")
        case .unverified, .conflict:
            self.init(
                text: name, symbol: "exclamationmark.triangle.fill", color: .orange, isSure: false,
                spoken: "\(name), unverified \(what)"
            )
        }
    }
}
