import BigInt
import CoreKit
import Foundation
import Observation
import web3

/// The wallet's payments: those that wait, those that went out, and the
/// user's own on their way (freedom-core's design 0022). The engine picks the
/// nonce, signs, keeps and sends, and follows each until it is final. What a
/// site has the user pay is shown here too.
@MainActor
@Observable
final class Payments: CoreListener {
    /// The newest first.
    private(set) var history: [PaymentRecord] = []
    /// Signed and not on a chain yet, by account and nonce.
    private(set) var waiting: [WaitingPayment] = []

    @ObservationIgnored private let runtime: CoreRuntime
    @ObservationIgnored private let chains: CoreChain
    @ObservationIgnored private let wallet: PhoneWallet
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// As many as the engine gives at once. Older ones aren't shown.
    private static let shown = 500

    init(runtime: CoreRuntime, chains: CoreChain, wallet: PhoneWallet) {
        self.runtime = runtime
        self.chains = chains
        self.wallet = wallet
        runtime.add(self)
    }

    // MARK: - What the engine has

    func began(_ run: CoreRuntime.Run) { if run.oldApp == .done { readAgain() } }
    func ended(_: CoreEnd) {}
    func heard(_ event: CoreEvent) { if event.name == "send.changed" { readAgain() } }

    private func readAgain() {
        let before = reading
        reading = Task {
            await before?.value
            try? await read()
        }
    }

    func read() async throws {
        let recent: Rows = try await runtime.ask(
            "payments.get_recent", Filtered(filters: .init(limit: Self.shown)), deadline: .immediate
        )
        var held: [WaitingPayment] = []
        var page = Page()
        repeat {
            let list: List = try await runtime.ask("send.list", page, deadline: .immediate)
            held += list.payments
            page.cursor = list.next
        } while page.cursor != nil
        history = recent.payments
        waiting = held.filter { !$0.mined }
    }

    /// Those that are final stay on their chains. One that isn't comes back.
    func clearHistory() async throws {
        let _: CoreSession.Nothing = try await runtime.ask("payments.clear", deadline: .immediate)
        try await read()
    }

    /// The payment that the next one of `account` would wait behind, if there
    /// is one.
    func blocker(of account: WalletAccount, chainID: Int) -> WaitingPayment? {
        waiting.first { $0.gap && $0.account == account.index && $0.chain_id == chainID }
    }

    /// Whether one of this account's may still go through that nobody saw go
    /// out. The next one could be the same payment once more.
    func hasUnresolved(ofAccount index: Int, chainID: Int) -> Bool {
        waiting.contains { $0.mayBeOut && $0.account == index && $0.chain_id == chainID }
    }

    // MARK: - The user's own

    /// `amount` of `token` to `recipient`, with the gas and the fees it takes
    /// now.
    func draft(_ amount: BigUInt, of token: Token, to recipient: EthereumAddress, from account: WalletAccount) async throws -> PaymentDraft {
        let data = try token.isNative ? Data() : ERC20Coder.encodeTransfer(to: recipient, amount: amount)
        let to = token.address ?? recipient, value = token.isNative ? amount : 0
        async let fees = chains.quote(chainID: token.chainID)
        let gas: String = try await chains.read(ChainAsk(chainID: token.chainID, method: "eth_estimateGas", params: [[
            "from": .string(account.address), "to": .string(to.asString()), "value": .string("0x" + String(value, radix: 16)),
            "data": .string(data.isEmpty ? "0x" : data.web3.hexString),
        ]])).value()
        guard let limit = Hex.bigUInt(gas), limit > 0 else { throw ChainFailure.unreadable }
        return PaymentDraft(
            account: account, recipient: recipient.toChecksumAddress(), amount: amount,
            chainID: token.chainID, to: to.toChecksumAddress(), value: value, data: data,
            // What it takes can grow until it is in a block.
            gasLimit: limit * 120 / 100, fees: try await fees, token: token
        )
    }

    /// How its fee compares with what is usual now. Nil if there is no
    /// saying.
    func verdict(on draft: PaymentDraft) async -> FeeVerdict? {
        do {
            let issued = try await confirm(draft, feeIsAgreed: false)
            let _: CoreSession.Nothing? = try? await runtime.ask("approval.discard", Confirmation(token: issued.token), as: .shell)
            return issued.fee_check
        } catch let unusual as UnusualFee {
            return unusual.verdict
        } catch {
            return nil
        }
    }

    /// The user has agreed to it. Throws `UnusualFee` where they have to
    /// agree to the fee by itself, a `PaymentFailure` if it didn't go out, and
    /// `PaymentLost` if nobody can say.
    func send(_ draft: PaymentDraft, feeIsAgreed: Bool) async throws -> SentPayment {
        if wallet.state != .unlocked { try await wallet.unlock() }
        let issued = try await confirm(draft, feeIsAgreed: feeIsAgreed)
        return try await handOver("send.start", Start(draft, token: issued.token))
    }

    private func confirm(_ draft: PaymentDraft, feeIsAgreed: Bool) async throws -> Issued {
        try await issue(
            Issue(kind: "wallet-send", account: draft.account.index, payload: .draft(draft), fee_ack: feeIsAgreed),
            chainID: draft.chainID
        )
    }

    /// The user's yes, which the engine takes once and within two minutes.
    private func issue(_ yes: Issue, chainID: Int) async throws -> Issued {
        await chains.lookUpUsualFee(chainID: chainID)
        do {
            return try await runtime.ask("approval.issue", yes, as: .shell, deadline: .immediate)
        } catch let error as CoreError {
            if let refused = error.details(Refused.self), refused.reason == "fee_check" {
                throw UnusualFee(verdict: refused.fee_check)
            }
            throw error
        }
    }

    // MARK: - Those that wait

    /// The same payment once more. It can only be paid once.
    func sendAgain(_ payment: WaitingPayment) async throws -> SentPayment {
        try await chains.settle()
        return try await handOver("send.again", Named(intent_id: payment.intent_id), as: .chrome)
    }

    /// What the network has to be paid for it to take `payment`'s place.
    func higherFees(for payment: WaitingPayment) async throws -> GasFees {
        try await chains.settle()
        let offer: Offer = try await runtime.ask("send.fees", Named(intent_id: payment.intent_id), deadline: .immediate)
        return offer.fees
    }

    /// The same payment with higher fees. Only one of the two can go
    /// through.
    func replace(_ payment: WaitingPayment, paying fees: GasFees, feeIsAgreed: Bool) async throws -> SentPayment {
        if wallet.state != .unlocked { try await wallet.unlock() }
        let yes = Issue(
            kind: "intent-replace", payload: .replacement(.init(intent_id: payment.intent_id, fees: fees)), fee_ack: feeIsAgreed
        )
        let issued = try await issue(yes, chainID: payment.chain_id)
        return try await handOver(
            "send.replace", Replacement(intent_id: payment.intent_id, fees: fees, token: issued.token)
        )
    }

    /// One that never left the phone.
    func discard(_ payment: WaitingPayment) async throws {
        let _: CoreSession.Nothing = try await runtime.ask("send.discard", Named(intent_id: payment.intent_id), deadline: .send)
        try await read()
    }

    /// One nobody could confirm, and that can't go through any more.
    func close(_ payment: WaitingPayment) async throws {
        guard let block = payment.couldnt_confirm?.block else { return }
        let _: CoreSession.Nothing = try await runtime.ask(
            "send.close", Closed(intent_id: payment.intent_id, block: block), deadline: .send
        )
        try await read()
    }

    private func handOver(
        _ method: String, _ params: some Encodable & Sendable, as caller: CoreCaller = .shell
    ) async throws -> SentPayment {
        let answer: Result<SentPayment, any Error>
        do {
            // A sheet that goes away doesn't take back what the user agreed to.
            answer = .success(try await Task { [runtime] in
                try await runtime.ask(method, params, as: caller, deadline: .send)
            }.value)
        } catch let error as CoreError where error.code != CoreError.stateUnknown {
            answer = .failure(PaymentFailure(error) ?? error)
        } catch {
            // It had the user's yes, and didn't get to say what it did with it.
            answer = .failure(PaymentLost())
        }
        try? await read()
        return try answer.get()
    }
}

/// The user has to agree to the fee by itself.
nonisolated struct UnusualFee: Error, Equatable { let verdict: FeeVerdict? }

// MARK: - Messages

nonisolated extension PaymentFailure {
    private struct Details: Decodable {
        let outcome: String
        let reason: Reason
        let intent_id: String?
        let earlier_out: Bool?
    }

    init?(_ error: CoreError) {
        guard error.code == "send_failed", let details = error.details(Details.self) else { return nil }
        self.init(
            reason: details.reason, wasRefused: details.outcome == "rejected",
            mayBeOut: details.earlier_out == true, isKept: details.intent_id != nil
        )
    }
}

nonisolated private struct Rows: Decodable { let payments: [PaymentRecord] }
nonisolated private struct List: Decodable { let payments: [WaitingPayment]; let next: String? }
nonisolated private struct Page: Encodable { var limit = 100; var cursor: String? }

nonisolated private struct Filtered: Encodable {
    struct Filters: Encodable { let limit: Int }

    let filters: Filters
}

/// `sign.transaction`'s form, without a nonce.
nonisolated private struct Transaction: Encodable {
    private enum Keys: CodingKey { case type, chain_id, gas_limit, to, value, data }

    let draft: PaymentDraft

    func encode(to encoder: Encoder) throws {
        try draft.fees.encode(to: encoder)
        var members = encoder.container(keyedBy: Keys.self)
        if case .legacy = draft.fees { try members.encode(0, forKey: .type) } else { try members.encode(2, forKey: .type) }
        try members.encode(String(draft.chainID), forKey: .chain_id)
        try members.encode(String(draft.gasLimit), forKey: .gas_limit)
        try members.encode(draft.to, forKey: .to)
        try members.encode(String(draft.value), forKey: .value)
        try members.encode(draft.data.isEmpty ? "0x" : draft.data.web3.hexString, forKey: .data)
    }
}

nonisolated private struct Replaced: Encodable { let intent_id: String; let fees: GasFees }

nonisolated private struct Issue: Encodable {
    enum Payload: Encodable {
        case draft(PaymentDraft)
        case replacement(Replaced)

        private enum Keys: CodingKey { case tx }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .draft(let draft):
                var members = encoder.container(keyedBy: Keys.self)
                try members.encode(Transaction(draft: draft), forKey: .tx)
            case .replacement(let replaced): try replaced.encode(to: encoder)
            }
        }
    }

    let kind: String
    var account: Int?
    let payload: Payload
    let fee_ack: Bool
}

nonisolated private struct Issued: Decodable { let token: String; let fee_check: FeeVerdict? }
nonisolated private struct Refused: Decodable { let reason: String?; let fee_check: FeeVerdict? }
nonisolated private struct Confirmation: Encodable { let token: String }
nonisolated private struct Named: Encodable { let intent_id: String }
nonisolated private struct Closed: Encodable { let intent_id: String; let block: Int }
nonisolated private struct Replacement: Encodable { let intent_id: String; let fees: GasFees; let token: String }
nonisolated private struct Offer: Decodable { let fees: GasFees }

nonisolated private struct Start: Encodable {
    struct Signer: Encodable { let address: String; let kind = "vault" }
    struct Asset: Encodable { let symbol: String; let decimals: Int }

    let account: Int
    let expect: Signer
    let tx: Transaction
    let token: String
    let asset: Asset

    init(_ draft: PaymentDraft, token: String) {
        account = draft.account.index
        expect = Signer(address: draft.account.address)
        tx = Transaction(draft: draft)
        self.token = token
        asset = Asset(symbol: draft.token.symbol, decimals: draft.token.decimals)
    }
}
