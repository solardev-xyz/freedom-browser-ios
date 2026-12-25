import BigInt
import SwiftUI
import web3

@MainActor
struct SendReviewView: View {
    let recipient: EthereumAddress
    /// Display-only — set when the user typed an ENS name in SendFlow, OR
    /// when reverse lookup hit on a hex-typed recipient. Bridge tx send
    /// (M5.6) doesn't go through this view, so this is forward-only here.
    var recipientName: AddressName = .none
    let amount: BigUInt
    let quote: TransactionService.Quote
    let chain: Chain
    let token: Token

    @Environment(TransactionService.self) private var txService
    @Environment(TabStore.self) private var tabStore
    @Environment(\.closeWalletSheet) private var closeWalletSheet

    @State private var stage: Stage = .form(isBroadcasting: false)
    @State private var confirmationTask: Task<Void, Never>?

    private enum Stage {
        case form(isBroadcasting: Bool)
        case inFlight(hash: String, outcome: Outcome)
        case failed(message: String)

        enum Outcome {
            case pending
            /// Nobody can say whether it was sent.
            case uncertain
            case confirmed(block: Int)
            case reverted
            case timedOut
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch stage {
                case .form(let isBroadcasting):
                    if !isBroadcasting, txService.hasUnresolved(from: quote.from, on: chain) { UncertainTransactionNote() }
                    details
                    PrimaryActionButton(
                        title: "Confirm send",
                        busyTitle: "Broadcasting…",
                        isWorking: isBroadcasting,
                        action: {
                            // A second tap can come before the button is off.
                            guard case .form(isBroadcasting: false) = stage else { return }
                            stage = .form(isBroadcasting: true)
                            Task { await broadcast() }
                        }
                    )
                case .inFlight(let hash, let outcome):
                    statusBanner(outcome: outcome)
                    hashCard(hash)
                    explorerLink(hash)
                    if case .pending = outcome { EmptyView() } else { doneButton }
                case .failed(let message):
                    VaultFailureView(
                        title: "Send failed",
                        message: message,
                        onRetry: { stage = .form(isBroadcasting: false) }
                    )
                }
            }
            .padding(20)
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { confirmationTask?.cancel() }
    }

    private var navigationTitle: String {
        switch stage {
        case .form: return "Review"
        case .inFlight: return "Transaction"
        case .failed: return "Send failed"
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
            row("Amount", BalanceFormatter.format(wei: amount, token: token))
            divider
            row("Network fee (max)", BalanceFormatter.format(wei: quote.maxFeeWei, symbol: chain.nativeSymbol))
            // "Total" only makes sense when amount and fee share a unit
            // (native sends). For ERC-20s, amount is in token units and
            // fee is in native — adding them would be misleading.
            if token.isNative {
                divider
                row("Total (max)", BalanceFormatter.format(wei: amount + quote.maxFeeWei, symbol: chain.nativeSymbol))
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
                Text(recipient.toChecksumAddress())
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.vertical, 8)
        } else {
            row("To", recipient.toChecksumAddress())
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

    // MARK: - In-flight pane

    private func statusBanner(outcome: Stage.Outcome) -> some View {
        HStack(spacing: 12) {
            switch outcome {
            case .pending:
                ProgressView().controlSize(.large)
                Text("Pending").font(.title2.weight(.semibold))
            case .uncertain:
                Image(systemName: "questionmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Maybe sent").font(.title2.weight(.semibold))
                    Text("It isn't certain whether the transaction was sent. It may still go through: check the explorer before you send again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .confirmed(let block):
                Image(systemName: "checkmark.seal.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Confirmed").font(.title2.weight(.semibold))
                    Text("At block \(block)").font(.caption).foregroundStyle(.secondary)
                }
            case .reverted:
                Image(systemName: "xmark.octagon.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Failed").font(.title2.weight(.semibold))
                    Text("It is in a block, but nothing was transferred.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .timedOut:
                Image(systemName: "clock.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Still pending").font(.title2.weight(.semibold))
                    Text("Check the explorer for status.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func hashCard(_ hash: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Transaction hash").font(.caption).foregroundStyle(.secondary)
            AddressPill(address: hash)
        }
    }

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

    private var doneButton: some View {
        Button("Done") { closeWalletSheet() }
            .buttonStyle(PrimaryActionStyle())
    }

    // MARK: - Actions

    private func broadcast() async {
        do {
            let txParams = try TransactionService.buildSend(
                token: token, recipient: recipient, amount: amount
            )
            let sent = try await txService.send(
                to: txParams.to,
                valueWei: txParams.value,
                data: txParams.data,
                quote: quote,
                on: chain,
                record: WalletTransactionContext(
                    kind: .walletSend, toAddress: recipient.asString(),
                    assetAddress: token.address?.asString(), assetSymbol: token.symbol,
                    assetDecimals: token.decimals, amount: amount
                )
            )
            stage = .inFlight(hash: sent.hash, outcome: sent.isCertain ? .pending : .uncertain)
            confirmationTask = Task { await awaitConfirmation(of: sent) }
        } catch {
            stage = .failed(message: error.localizedDescription)
        }
    }

    private func awaitConfirmation(of sent: SentTransaction) async {
        let outcome: Stage.Outcome
        do {
            outcome = .confirmed(block: try await txService.awaitConfirmation(hash: sent.hash, on: chain))
        } catch TransactionService.Error.transactionReverted {
            outcome = .reverted
        } catch {
            outcome = sent.isCertain ? .timedOut : .uncertain
        }
        if Task.isCancelled { return }
        stage = .inFlight(hash: sent.hash, outcome: outcome)
    }
}
