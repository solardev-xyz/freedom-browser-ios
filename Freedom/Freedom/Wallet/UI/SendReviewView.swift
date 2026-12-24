import BigInt
import SwiftUI
import web3

@MainActor
struct SendReviewView: View {
    /// Display-only — set when the user typed a name in SendFlow, or when the
    /// lookup of a typed address found one.
    var recipientName: AddressName = .none
    let draft: PaymentDraft
    let chain: Chain

    @Environment(Payments.self) private var payments
    @Environment(TabStore.self) private var tabStore
    @Environment(\.closeWalletSheet) private var closeWalletSheet

    /// What the engine says of the fee. Nil: it doesn't know what is usual.
    @State private var verdict: FeeVerdict?
    @State private var hasVerdict = false
    /// The user has been told to look at the fee, and it's their second yes.
    @State private var isFeeAsked = false
    @State private var isSending = false
    @State private var sent: SentPayment?
    @State private var failure: String?
    @State private var isLost = false

    private var token: Token { draft.token }
    private var hasHighFee: Bool { verdict?.above == true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let sent {
                    SentPaymentView(sent: sent)
                    explorerLink(sent.hash)
                    Button("Done") { closeWalletSheet() }.buttonStyle(PrimaryActionStyle())
                } else if let failure {
                    if isLost {
                        // Going back would send another one.
                        WalletFailureView(title: "Maybe sent", message: failure, action: "Done") { closeWalletSheet() }
                    } else {
                        WalletFailureView(title: "Not sent", message: failure) { self.failure = nil }
                    }
                } else {
                    review
                }
            }
            .padding(20)
        }
        .navigationTitle(sent == nil ? "Review" : "Transaction")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isSending)
        .task {
            guard !hasVerdict else { return }
            verdict = await payments.verdict(on: draft)
            hasVerdict = true
        }
    }

    @ViewBuilder private var review: some View {
        if payments.hasUnresolved(ofAccount: draft.account.index, chainID: chain.id) {
            UncertainTransactionNote()
        } else if payments.blocker(of: draft.account, chainID: chain.id) != nil {
            PromptNote(
                "This payment will wait behind an earlier one that hasn't gone through yet. Send that one again or raise its fee first, under Activity.",
                systemImage: "clock.fill", isWarning: true
            )
        }
        details
        if hasHighFee {
            PromptNote(
                "This network fee is \(verdict?.ratio ?? "many")× today's network fee."
                    + (isFeeAsked ? " Check it, then press again to pay it." : ""),
                systemImage: "exclamationmark.triangle.fill", isWarning: true
            )
        } else if hasVerdict, verdict?.comparable != true {
            Text("This fee couldn't be compared with today's network fee.").font(.caption).foregroundStyle(.secondary)
        }
        PrimaryActionButton(
            title: isFeeAsked ? "Send anyway" : "Confirm send", busyTitle: "Sending…", isWorking: isSending
        ) {
            // A second tap can come before the button is off.
            guard !isSending else { return }
            guard !hasHighFee || isFeeAsked else { return isFeeAsked = true }
            isSending = true
            Task { await send() }
        }
    }

    // MARK: - Review pane

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            row("Network", chain.displayName)
            divider
            row("Asset", token.symbol)
            divider
            recipientRow
            divider
            row("Amount", BalanceFormatter.format(wei: draft.amount, token: token))
            divider
            row("Network fee (max)", BalanceFormatter.format(wei: draft.maxFee, symbol: chain.nativeSymbol))
            // "Total" only makes sense when amount and fee share a unit
            // (native sends). For ERC-20s, amount is in token units and
            // fee is in native — adding them would be misleading.
            if token.isNative {
                divider
                row("Total (max)", BalanceFormatter.format(wei: draft.amount + draft.maxFee, symbol: chain.nativeSymbol))
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var recipientRow: some View {
        if recipientName != .none {
            // Address stays the canonical recipient; the name is decorative
            // but the unverified glyph is load-bearing — it's the only
            // surface for the on-chain spoof signal before approval.
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text("To").foregroundStyle(.secondary)
                    Spacer()
                    AddressNameLabel(name: recipientName)
                }
                Text(draft.recipient)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.vertical, 8)
        } else {
            row("To", draft.recipient)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.system(.footnote, design: .monospaced))
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 8)
    }

    private var divider: some View {
        Divider().opacity(0.3)
    }

    // MARK: - Sending

    /// Opens in Freedom's own tab, not Safari (same as the Activity detail).
    private func explorerLink(_ hash: String) -> some View {
        Button {
            tabStore.open(chain.explorerURL(forTx: hash), inBackground: false, from: nil)
            closeWalletSheet()
        } label: {
            Label("View on \(chain.displayName) explorer", systemImage: "safari")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private func send() async {
        do {
            sent = try await payments.send(draft, feeIsAgreed: isFeeAsked)
        } catch let unusual as UnusualFee {
            // It wasn't when the screen opened.
            (verdict, isFeeAsked) = (unusual.verdict, true)
        } catch {
            isLost = error is PaymentLost
            failure = WalletFailure.text(error)
        }
        isSending = false
    }
}

/// How a payment that was just sent is getting on.
private struct SentPaymentView: View {
    @Environment(Payments.self) private var payments
    let sent: SentPayment

    private var status: PaymentRecord.Status {
        payments.history.first { $0.id == sent.payment_id || $0.metadata?.intentId == sent.intent_id }?.status ?? .pending
    }

    var body: some View {
        HStack(spacing: 12) {
            if status == .pending, sent.isCertain {
                ProgressView().controlSize(.large)
            } else {
                Image(systemName: symbol).font(.largeTitle).foregroundStyle(color)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title2.weight(.semibold))
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("Transaction hash").font(.caption).foregroundStyle(.secondary)
            AddressPill(address: sent.hash)
        }
    }

    private var title: String {
        switch status {
        case .pending: sent.isCertain ? "Pending" : "Maybe sent"
        case .confirmed: "Confirmed"
        case .failed: "Failed"
        case .taken, .dropped: "Didn't go through"
        case .unconfirmed: "Couldn't confirm"
        }
    }

    private var note: String? {
        switch status {
        case .pending:
            sent.isCertain
                ? "It is on its way. You can close this: Activity shows how it ends."
                : "It isn't certain whether it was sent. It may still go through, so check the explorer before you send another one."
        case .confirmed: nil
        case .failed: "It is in a block, but nothing was transferred."
        case .taken, .dropped: "Another transaction of this account took its place."
        case .unconfirmed: "Check the explorer to see what happened."
        }
    }

    private var symbol: String {
        switch status {
        case .confirmed: "checkmark.seal.fill"
        case .failed, .taken, .dropped: "xmark.octagon.fill"
        case .pending, .unconfirmed: "questionmark.circle.fill"
        }
    }

    private var color: Color {
        switch status {
        case .confirmed: .green
        case .failed, .taken, .dropped: .red
        case .pending, .unconfirmed: .orange
        }
    }
}
