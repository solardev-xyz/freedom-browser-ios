import BigInt
import SwiftUI
import web3

/// Wallet → Activity: the payments that still wait and need something, then
/// all that went out, the newest first.
@MainActor
struct WalletActivityView: View {
    @Environment(Payments.self) private var payments
    @Environment(ChainStore.self) private var chainStore
    @State private var showClearConfirmation = false
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
                if !payments.waiting.isEmpty {
                    Text("Payments waiting").font(.headline)
                    Text("They are signed but not final yet. Sending one again sends the same payment: it can only be paid once.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(payments.waiting) { WaitingPaymentCard(payment: $0) }
                    if !payments.history.isEmpty { Text("All payments").font(.headline).padding(.top, 8) }
                }
                ForEach(payments.history) { entry in
                    NavigationLink {
                        WalletActivityDetailView(entryID: entry.id)
                    } label: {
                        WalletActivityRow(entry: entry, chain: chainStore.chain(id: entry.chainId))
                    }
                    .buttonStyle(.plain)
                }
                if payments.history.isEmpty, payments.waiting.isEmpty { emptyState }
            }
            .padding(20)
        }
        .navigationTitle("Activity")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !payments.history.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) { showClearConfirmation = true } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Clear activity")
                }
            }
        }
        .confirmationDialog("Clear activity?", isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button("Clear all", role: .destructive) { Task { await clear() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes the list on this phone. What was sent stays on its chain, and a payment that isn't final yet comes back.")
        }
        .task { try? await payments.read() }
    }

    private func clear() async {
        failure = nil
        do { try await payments.clearHistory() } catch { failure = WalletFailure.text(error) }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("No transactions yet").font(.title3).fontWeight(.semibold)
            Text("What you send, and what sites ask you to send, shows up here with its status.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .promptCard()
    }
}

// MARK: - Those that wait

/// One payment that isn't final, and what the engine says can be done about
/// it.
@MainActor
private struct WaitingPaymentCard: View {
    @Environment(Payments.self) private var payments
    @Environment(PhoneWallet.self) private var wallet
    @Environment(ChainStore.self) private var chainStore
    @Environment(TabStore.self) private var tabStore
    @Environment(\.closeWalletSheet) private var closeWalletSheet
    let payment: WaitingPayment

    private enum Question: Equatable {
        case again, discard, close
        case fees(GasFees)
    }

    @State private var question: Question?
    @State private var isFeeAsked = false
    @State private var ratio: String?
    @State private var isWorking = false
    @State private var note: String?
    @State private var isFailure = false

    private var chain: Chain? { chainStore.chain(id: payment.chain_id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.callout.weight(.semibold))
            Text(meta).font(.caption).foregroundStyle(.secondary)
            if let origin = payment.origin {
                Text("Requested by \(origin)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Text(note ?? standing).font(.caption).foregroundStyle(isFailure || needsHelp ? .orange : .secondary)
            if let question { ask(question) } else { buttons }
            if let chain {
                Button("View on explorer") {
                    tabStore.open(chain.explorerURL(forTx: payment.hash), inBackground: false, from: nil)
                    closeWalletSheet()
                }
                .font(.caption)
            }
        }
        .promptCard()
        .disabled(isWorking)
    }

    private var title: String {
        // The history has the token's name.
        let record = payments.history.first { $0.metadata?.intentId == payment.intent_id }
        return WalletActivityFormatting.title(payment, record, chain: chain)
    }

    private var meta: String {
        let account = wallet.accounts.first { $0.index == payment.account }?.name ?? payment.sender?.shortenedHex()
        let sent = payment.created_at_ms.map {
            SwarmPublishHistoryFormatting.relativeTime(Date(timeIntervalSince1970: Double($0) / 1000))
        }
        return [account, chain?.displayName ?? "Chain \(payment.chain_id)", "nonce \(payment.nonce)", sent]
            .compactMap(\.self).joined(separator: " · ")
    }

    private var needsHelp: Bool {
        payment.couldnt_confirm != nil || [.refused, .notSent, .uncertain, .absent].contains(payment.attention)
    }

    private var standing: String {
        if payment.couldnt_confirm != nil {
            return "We couldn't confirm whether this payment went through. It stays here, and the wallet keeps checking."
        }
        return switch payment.attention {
        case .sending: "Sending…"
        case .sent: "Sent, waiting for confirmation"
        case .uncertain: "Maybe sent. It may still go through."
        case .refused: "The network refused it."
        case .notSent: "Not sent; nothing left this phone."
        case .absent: "Not on chain yet"
        case .pending: "Pending"
        }
    }

    private var buttons: some View {
        HStack {
            if payment.may.contains(.again) {
                Button("Send again") {
                    // The site's request may have moved on since.
                    if payment.origin != nil { question = .again } else { act("Sent again.") { try await payments.sendAgain(payment) } }
                }
            }
            if payment.may.contains(.replace) { Button("Raise the fee") { offer() } }
            if payment.may.contains(.discard) { Button("Give it up", role: .destructive) { question = .discard } }
            if payment.may.contains(.close) { Button("Close", role: .destructive) { question = .close } }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private func ask(_ question: Question) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(words(of: question)).font(.caption)
            if isFeeAsked {
                Text("That is \(ratio ?? "many")× today's network fee. Check it, then press again to pay it.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Button(label(of: question), role: [.discard, .close].contains(question) ? .destructive : nil) { answer(question) }
                    .buttonStyle(.borderedProminent)
                Button("Cancel") { (self.question, isFeeAsked) = (nil, false) }.buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
    }

    private func words(of question: Question) -> String {
        switch question {
        case .again: "Send the payment \(payment.origin ?? "the site") requested again? It is the same signed payment."
        case .discard: "Give this payment up? It never left this phone, and won't be sent any more."
        case .close: "We couldn't confirm whether this payment went through. It can no longer be sent. Check the explorer to see what happened."
        case .fees(let fees):
            "New price for the network: up to \(gwei(fees.maximum)) gwei for each unit of gas. It is the same payment, signed again. Only one of the two can go through."
        }
    }

    private func label(of question: Question) -> String {
        switch question {
        case .again: "Send again"
        case .discard: "Give it up"
        case .close: "Close payment"
        case .fees: isFeeAsked ? "Send anyway" : "Confirm"
        }
    }

    private func gwei(_ price: BigUInt) -> String { BalanceFormatter.formatAmount(wei: price, decimals: 9, maxFractionDigits: 3) }

    private func answer(_ question: Question) {
        switch question {
        case .again: act("Sent again.") { try await payments.sendAgain(payment) }
        case .discard: act(nil) { try await payments.discard(payment) }
        case .close: act(nil) { try await payments.close(payment) }
        case .fees(let fees):
            act("Replaced with a higher fee.") { try await payments.replace(payment, paying: fees, feeIsAgreed: isFeeAsked) }
        }
    }

    private func offer() {
        act(nil, isDone: false) { question = .fees(try await payments.higherFees(for: payment)) }
    }

    private func act<Result>(_ done: String?, isDone: Bool = true, _ body: @escaping () async throws -> Result) {
        Task {
            (isWorking, isFailure, note) = (true, false, nil)
            do {
                let result = try await body()
                note = (result as? SentPayment)?.isCertain == false ? "Maybe sent. It may still go through." : done
                if isDone { (question, isFeeAsked) = (nil, false) }
            } catch let unusual as UnusualFee {
                (isFeeAsked, ratio) = (true, unusual.verdict?.ratio)
            } catch {
                (question, isFeeAsked) = (nil, false)
                (note, isFailure) = (WalletFailure.text(error), true)
            }
            isWorking = false
        }
    }
}

// MARK: - The history

@MainActor
struct WalletActivityRow: View {
    let entry: PaymentRecord
    let chain: Chain?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.kind == .site ? "globe" : "arrow.up.right")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(WalletActivityFormatting.title(entry, chain: chain))
                    .font(.callout).fontWeight(.medium)
                    .lineLimit(1)
                Text(WalletActivityFormatting.subtitle(entry, chain: chain))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            WalletActivityStatusBadge(status: entry.status)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

struct WalletActivityStatusBadge: View {
    let status: PaymentRecord.Status

    var body: some View {
        Text(label)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch status {
        case .pending: "Pending"
        case .confirmed: "Confirmed"
        case .failed: "Failed"
        case .taken: "Taken"
        case .dropped: "Dropped"
        case .unconfirmed: "Couldn't confirm"
        }
    }

    private var color: Color {
        switch status {
        case .pending, .unconfirmed: .orange
        case .confirmed: .green
        case .failed, .taken, .dropped: .red
        }
    }
}

enum WalletActivityFormatting {
    static func title(_ entry: PaymentRecord, chain: Chain?) -> String {
        title(
            "Sent", amount: entry.amount, asset: entry.asset, symbol: entry.metadata?.symbol, decimals: entry.metadata?.decimals,
            kind: entry.kind, chain: chain
        )
    }

    /// One that waits may not have been sent.
    static func title(_ payment: WaitingPayment, _ record: PaymentRecord?, chain: Chain?) -> String {
        title(
            "Payment of", amount: payment.amount, asset: payment.asset, symbol: record?.metadata?.symbol,
            decimals: record?.metadata?.decimals, kind: payment.kind, chain: chain
        )
    }

    /// A token nobody has named the decimals of isn't given an amount: it
    /// would be off by any factor.
    static func title(
        _ what: String, amount: String?, asset: String?, symbol: String?, decimals: Int?, kind: PaymentKind, chain: Chain?
    ) -> String {
        let known = asset.flatMap { asset in
            chain.flatMap { TokenRegistry.tokens(for: $0).first { $0.address?.asString().lowercased() == asset.lowercased() } }
        }
        let decimals = decimals ?? known?.decimals ?? (asset == nil ? BalanceFormatter.nativeDecimals : nil)
        let symbol = symbol ?? known?.symbol ?? (asset == nil ? chain?.nativeSymbol : nil) ?? "tokens"
        guard let amount = amount.flatMap({ BigUInt($0) }), let decimals else { return kind == .site ? "Contract call" : "\(what) \(symbol)" }
        if amount == 0, kind == .site { return "Contract call" }
        return "\(what) \(BalanceFormatter.format(wei: amount, decimals: decimals, symbol: symbol))"
    }

    static func subtitle(_ entry: PaymentRecord, chain: Chain?) -> String {
        var parts: [String] = []
        if let origin = entry.origin { parts.append(origin) } else if let to = entry.toAddress { parts.append("to \(to.shortenedHex())") }
        if let chain { parts.append(chain.displayName) }
        parts.append(SwarmPublishHistoryFormatting.relativeTime(entry.created))
        return parts.joined(separator: " · ")
    }

    /// Gas actually paid, when the receipt carried both fields.
    static func fee(_ entry: PaymentRecord, chain: Chain?) -> String? {
        func amount(_ text: String?) -> BigUInt? {
            text.flatMap { $0.hasPrefix("0x") ? BalanceFormatter.parse(weiHex: $0) : BigUInt($0) }
        }
        guard let chain, let used = amount(entry.gasUsed), let price = amount(entry.gasPrice) else { return nil }
        return BalanceFormatter.format(wei: used * price, on: chain)
    }

    static func note(_ entry: PaymentRecord) -> String? {
        switch entry.status {
        case .failed: entry.metadata?.failureReason ?? "It is in a block, but nothing was transferred."
        case .taken:
            "Another transaction from this account used this payment's place in the queue, so this payment will never go through. That transaction may have done the same thing."
        case .unconfirmed: "You closed this payment. We couldn't confirm whether it went through. Check the explorer to see what happened."
        case .pending, .confirmed, .dropped: nil
        }
    }
}

/// One transaction: what, where, status, and the explorer link.
@MainActor
struct WalletActivityDetailView: View {
    @Environment(Payments.self) private var payments
    @Environment(ChainStore.self) private var chainStore
    @Environment(TabStore.self) private var tabStore
    @Environment(\.closeWalletSheet) private var closeWalletSheet

    let entryID: Int

    var body: some View {
        if let entry = payments.history.first(where: { $0.id == entryID }) {
            let chain = chainStore.chain(id: entry.chainId)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(WalletActivityFormatting.title(entry, chain: chain)).font(.title3).fontWeight(.semibold)
                        WalletActivityStatusBadge(status: entry.status)
                        if let note = WalletActivityFormatting.note(entry) {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        if let from = entry.fromAddress { row("From", from, isExact: true) }
                        if let to = entry.toAddress { row("To", to, isExact: true) }
                        if let origin = entry.origin { row("Requested by", origin) }
                        if let chain { row("Chain", chain.displayName) }
                        if let hash = entry.txHash { row("Transaction", hash, isExact: true) }
                        row("Sent", entry.created.formatted(date: .abbreviated, time: .shortened))
                        if let confirmed = entry.confirmed {
                            row("Confirmed", confirmed.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let fee = WalletActivityFormatting.fee(entry, chain: chain) { row("Network fee", fee) }
                    }
                    .promptCard()
                    if let hash = entry.txHash {
                        if let chain {
                            Button {
                                tabStore.open(chain.explorerURL(forTx: hash), inBackground: false, from: nil)
                                closeWalletSheet()
                            } label: {
                                Label("View on explorer", systemImage: "safari")
                            }
                            .buttonStyle(PrimaryActionStyle())
                        }
                        Button("Copy transaction hash") { UIPasteboard.general.string = hash }
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(20)
            }
            .navigationTitle("Transaction")
            .navigationBarTitleDisplayMode(.inline)
        } else {
            ContentUnavailableView("Transaction removed", systemImage: "clock.arrow.circlepath")
        }
    }

    private func row(_ label: String, _ value: String, isExact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            if isExact {
                ExactText(text: value, style: .caption1)
            } else {
                Text(value).font(.callout).textSelection(.enabled)
            }
        }
    }
}
