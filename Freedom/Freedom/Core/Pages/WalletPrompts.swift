import BigInt
import SwiftUI
import web3

/// Which account a site is to know.
struct ConnectPrompt: View {
    let prompt: CorePrompt
    let view: ConnectView
    @State private var picked: Int?

    private var choice: Int? { picked ?? view.defaultIndex ?? view.accounts.first?.index }

    var body: some View {
        PromptForm(prompt: prompt, title: "Connect wallet", caption: "This site wants to connect") {
            if let choice {
                Text("You'll share this account with the site:")
                    .font(.caption).foregroundStyle(.secondary)
                accounts(choice)
                Text("The site can read its balance and ask for signatures and payments. You can disconnect it later under Connected sites in your wallet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                PrimaryActionButton(title: "Connect", systemImage: "checkmark") {
                    prompt.decide(.approved(["walletIndex": .number(Double(choice))]))
                }
            } else {
                PromptNote("Set up a wallet first, then try again.", systemImage: "exclamationmark.circle")
            }
        }
    }

    private func accounts(_ choice: Int) -> some View {
        VStack(spacing: 0) {
            ForEach(view.accounts) { account in
                Button { picked = account.index } label: {
                    HStack {
                        AccountLine(account: account)
                        Spacer()
                        if account.index == choice {
                            Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(account.index == choice ? .isSelected : [])
                if account.id != view.accounts.last?.id { Divider().padding(.vertical, 10) }
            }
        }
        .promptCard()
    }
}

struct AccountLine: View {
    let account: AccountView

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(account.name).font(.subheadline.weight(.semibold))
            if let address = account.address {
                Text(address)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}

/// A message or typed data, as it is signed.
struct SignPrompt: View {
    let prompt: CorePrompt
    let view: SignView
    @State private var isAlways = false

    var body: some View {
        PromptForm(prompt: prompt, title: title, caption: caption) {
            WithOpenWallet {
                if let message = view.message { show(message) }
                if let typed = view.typedData { show(typed) }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Signs as").font(.caption).foregroundStyle(.secondary)
                    AccountLine(account: view.account)
                }
                .promptCard()
                if view.offersAlways {
                    ApprovalAutoApproveCard(
                        label: "Don't ask again for signatures",
                        caption: "For 30 days and this site only. A signature with a warning is always asked for.",
                        isOn: $isAlways
                    )
                }
                Text("A signature can allow others to act for you. Only sign for sites that you trust.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                PrimaryActionButton(title: "Sign", systemImage: "signature") {
                    prompt.decide(.approved(["alwaysAllow": .bool(isAlways)]))
                }
            }
        }
    }

    private var title: String { view.typedData == nil ? "Sign message" : "Sign data" }
    private var caption: String {
        view.typedData == nil ? "This site wants you to sign a message" : "This site wants you to sign typed data"
    }

    @ViewBuilder private func show(_ message: SignView.Message) -> some View {
        if message.rawHash {
            PromptNote(
                "This is a raw 32-byte value. Signing it can allow things that can't be shown here.",
                systemImage: "exclamationmark.triangle.fill", isWarning: true
            )
        }
        Text("Message").font(.caption).foregroundStyle(.secondary)
        PromptText(text: message.text ?? message.hex, isCode: message.text == nil)
    }

    @ViewBuilder private func show(_ typed: SignView.TypedData) -> some View {
        let words = TypedDataText(view: typed.view)
        ForEach(words.warnings(typed.warnings, network: view.chain, names: view.chains ?? [:]), id: \.self) {
            PromptNote($0, systemImage: "exclamationmark.triangle.fill", isWarning: true)
        }
        Text("Data").font(.caption).foregroundStyle(.secondary)
        PromptText(text: words.text)
        if let ignored = words.ignored { PromptNote(ignored, systemImage: "info.circle") }
    }
}

/// A payment or a contract call, with its fee.
struct SendPrompt: View {
    @Environment(NameResolver.self) private var names
    @Environment(Payments.self) private var payments
    let prompt: CorePrompt
    let view: SendView
    @State private var name = AddressName.none
    @State private var isAlways = false
    /// The user has been told to look at the fee, and it's their second yes.
    @State private var isFeeAsked = false

    private var symbol: String { view.chain.symbol ?? "ETH" }
    private var value: BigUInt { BigUInt(view.tx.value) ?? 0 }
    private var fee: BigUInt? { view.fee?.estimate.flatMap { BigUInt($0) } }
    private var data: Data { view.tx.data.web3.hexData ?? Data() }
    private var hasHighFee: Bool { view.feeCheck?.above == true }
    private var asksForFee: Bool { hasHighFee && (isFeeAsked || view.feeAskAgain) }

    var body: some View {
        PromptForm(
            prompt: prompt, title: "Send transaction", caption: "This site wants to send a transaction"
        ) {
            WithOpenWallet {
                if payments.hasUnresolved(ofAccount: view.account.index, chainID: view.chain.id) {
                    UncertainTransactionNote()
                }
                recipient
                amount
                if !data.isEmpty { call }
                costs
                if view.alwaysAllow {
                    ApprovalAutoApproveCard(label: alwaysLabel, caption: alwaysCaption, isOn: $isAlways)
                }
                if hasHighFee { feeWarning }
                Text("What is sent can't be taken back. Only approve it if you know the site.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if fee == nil {
                    PromptNote("This can't be sent: the network fee couldn't be worked out. Often there isn't enough \(symbol) in the wallet, or the transaction would fail.",
                               systemImage: "exclamationmark.circle")
                } else {
                    SlideToApprove(title: asksForFee ? "Slide to send anyway" : "Slide to approve", action: approve)
                        .id(asksForFee)
                }
            }
        }
        .task { await lookUp() }
    }

    private func approve() {
        guard !hasHighFee || asksForFee else { return isFeeAsked = true }
        prompt.decide(.approved(["alwaysAllow": .bool(isAlways), "feeAcknowledged": .bool(hasHighFee)]))
    }

    private func lookUp() async {
        guard !view.tx.to.isEmpty else { return }
        name = (try? await names.reverseResolve(address: EthereumAddress(view.tx.to), chainID: view.chain.id)) ?? .none
    }

    private var recipient: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("To").font(.caption).foregroundStyle(.secondary)
                Spacer()
                AddressNameLabel(name: name)
            }
            ExactText(text: view.tx.to.isEmpty ? "A new contract" : view.tx.to)
        }
        .promptCard()
    }

    private var amount: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Amount").font(.caption).foregroundStyle(.secondary)
            Text(BalanceFormatter.format(wei: value, symbol: symbol)).font(.title3.weight(.semibold))
        }
        .promptCard()
    }

    private var call: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Contract call", systemImage: "doc.text.magnifyingglass").font(.caption)
                Spacer()
                Text(data.count == 1 ? "1 byte" : "\(data.count) bytes").font(.caption2).foregroundStyle(.secondary)
            }
            // What it calls, and the first word of what it says.
            ExactText(
                text: String(view.tx.data.prefix(74)) + (view.tx.data.count > 74 ? "…" : ""),
                style: .caption2, color: .secondaryLabel
            )
        }
        .promptCard()
    }

    private var costs: some View {
        VStack(alignment: .leading, spacing: 6) {
            ApprovalLabeledRow(label: "From", value: view.account.name, valueFont: .callout)
            ApprovalLabeledRow(label: "Network", value: view.chain.label, valueFont: .callout)
            if let fee {
                ApprovalLabeledRow(label: "Fee, at most", value: BalanceFormatter.format(wei: fee, symbol: symbol))
                // Next to a payment of nothing, the sum would look like one.
                if value > 0 {
                    ApprovalLabeledRow(
                        label: "Total", value: BalanceFormatter.format(wei: value + fee, symbol: symbol),
                        valueFont: .callout, valueWeight: .semibold
                    )
                }
            }
            if view.feeCheck?.comparable == false {
                Text("This fee couldn't be compared with today's network fee.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .promptCard()
    }

    private var feeWarning: some View {
        PromptNote(
            "This network fee is \(view.feeCheck?.ratio ?? "many")× today's network fee."
                + (asksForFee ? " Check it, then slide again to pay it." : ""),
            systemImage: "exclamationmark.triangle.fill", isWarning: true
        )
    }

    private var alwaysLabel: String {
        ERC20Selectors.label(for: String(view.tx.data.prefix(10))).map { "Don't ask again for \($0) here" }
            ?? "Don't ask again for this kind of call"
    }

    private var alwaysCaption: String {
        // Joined, so that no line breaks in it.
        let function = view.tx.data.prefix(10).map(String.init).joined(separator: "\u{2060}")
        return "For 30 days, for this site and this function (\(function)) of this contract, "
            + "with at most \(BalanceFormatter.format(wei: value, symbol: symbol)) each time. "
            + "Amounts of tokens aren't limited."
    }
}
