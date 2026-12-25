import Foundation
import OSLog
import web3

private let log = Logger(subsystem: "com.browser.Freedom", category: "AntChain")

/// Serves the embedded Swarm node's Gnosis JSON-RPC requests from the
/// app's chain-data router — desktop's `ant-chain-bridge.js` (PR #419)
/// over ant's host transport callback (`ant_set_chain_transport`, ant
/// #77) instead of a loopback HTTP endpoint.
///
/// Ant keeps issuing exactly the eight requests it always issued; this
/// only decides where they are answered: reads follow Gnosis's
/// configured policy (Myotis → Colibri → RPC quorum → direct), signed
/// transactions the broadcast policy. A read that exhausts every source
/// comes back as a JSON-RPC error, never as a fabricated empty result
/// and never as a `-32000` (ant's "coverage gap, ask the pinned URL
/// instead" signal — for a broadcast that would be a second send).
///
/// The callback runs on ant's blocking pool; `serve` blocks that thread
/// on a main-actor task. `SwarmNode` never calls into ant from the
/// main actor while a start is in flight, so the two never wait on each
/// other.
@MainActor
final class AntChainBridge {
    static let chainID = 100
    static let readMethods: Set<String> = [
        "eth_call", "eth_getBalance", "eth_getLogs", "eth_getTransactionReceipt",
        "eth_getTransactionCount", "eth_blockNumber", "eth_getCode",
    ]
    static let broadcastMethod = "eth_sendRawTransaction"
    /// Desktop `MAX_RESPONSE`: a body ant would not accept anyway.
    static let maxResponseBytes = 16 * 1024 * 1024
    static let maxErrorMessage = 500
    /// A log scan gets a longer quorum budget than an interactive read:
    /// a full-history answer can take seconds. The direct tier gets the
    /// same per endpoint. It fits `requestTimeout` with room for the
    /// router's own handling (desktop `LOG_SCAN_QUORUM_TIMEOUT_MS`).
    static let logScanQuorumTimeout: TimeInterval = 30
    /// Desktop `timeoutMs`: the whole routed request.
    static let requestTimeout: TimeInterval = 120

    /// Three blocks without a receipt: the same transaction goes out
    /// again, through a public server.
    static let resendAfter: TimeInterval = 15
    /// A transaction's number is used, and the servers have said for this
    /// long that they have no receipt for it: something else used it.
    static let receiptLag: TimeInterval = 60

    private let router: ChainDataRouter
    let sent: AntSentTransactions

    init(router: ChainDataRouter, sent: AntSentTransactions? = nil) {
        self.router = router
        self.sent = sent ?? AntSentTransactions()
    }

    /// The closure `SwarmNode.chainTransport` takes. Blocks the calling
    /// (non-main) thread until the router answers.
    nonisolated var transport: @Sendable (String) -> String? {
        { [self] request in
            let box = ResultBox()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                box.value = await self.serve(request)
                done.signal()
            }
            done.wait()
            return box.value
        }
    }

    /// One JSON-RPC request in, one response body out (`nil` only when
    /// the request cannot even be parsed as JSON — ant then falls back
    /// to its pinned URL, which is also what it does for a body it can't
    /// read).
    func serve(_ raw: String) async -> String? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return Self.encode(Self.errorBody(id: NSNull(), code: -32700, message: "Invalid JSON"))
        }
        guard let request = object as? [String: Any],
              request["jsonrpc"] as? String == "2.0",
              let id = request["id"], Self.validID(id),
              let params = request["params"] as? [Any] else {
            return Self.encode(Self.errorBody(id: NSNull(), code: -32600, message: "Single JSON-RPC request with id and params required"))
        }
        let method = request["method"] as? String ?? ""
        // The bridge serves one chain, so it answers the chain id itself.
        // ant v0.5.58+ keys its saved wallet scan by it and asks first; a
        // refusal fails the scan before any log is read (desktop #508).
        if method == "eth_chainId" {
            return Self.encode(["jsonrpc": "2.0", "id": id, "result": "0x" + String(Self.chainID, radix: 16)])
        }
        guard Self.readMethods.contains(method) || method == Self.broadcastMethod else {
            return Self.encode(Self.errorBody(id: id, code: -32601, message: "Method not available to Ant"))
        }

        do {
            let result: Any
            let source: ChainSource
            if method == Self.broadcastMethod {
                guard params.count == 1, let rawTransaction = params[0] as? String,
                      let transaction = SignedTransactionInspector.fields(rawTransaction: rawTransaction),
                      transaction.chainID == Self.chainID else {
                    return Self.encode(Self.errorBody(id: id, code: -32602, message: "Expected a signed Gnosis transaction"))
                }
                sent.noteSending(transaction, raw: rawTransaction)
                let receipt = try await withTimeout(Self.requestTimeout) {
                    try await self.router.broadcast(chainID: Self.chainID, rawTransaction: rawTransaction)
                }
                result = receipt.hash
                source = receipt.source
            } else {
                var options = ChainDataRouter.Options()
                // Ant's polling must not queue ahead of wallet/app reads.
                options.background = true
                if method == "eth_getLogs" {
                    options = Self.logScanOptions(params: params)
                }
                let answer = try await withTimeout(Self.requestTimeout) {
                    try await self.router.request(chainID: Self.chainID, method: method, params: params, context: .wallet, options: options)
                }
                result = note(answer.result, of: method, params: params)
                source = answer.source
            }
            let body: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            guard let encoded = Self.encode(body) else {
                return Self.encode(Self.errorBody(id: id, code: -32002, message: "Chain response is not JSON"))
            }
            if encoded.utf8.count > Self.maxResponseBytes {
                return Self.encode(Self.errorBody(id: id, code: -32002, message: "Chain response exceeds bridge limit"))
            }
            log.info("[Ant chain] \(method, privacy: .public) via \(source.rawValue, privacy: .public)")
            return encoded
        } catch {
            let reply = Self.errorReply(method: method, error: error)
            log.warning("[Ant chain] \(method, privacy: .public) failed (\(reply.code))")
            return Self.encode(Self.errorBody(id: id, code: reply.code, message: reply.message, data: reply.data))
        }
    }

    // MARK: - What the node sent

    /// Keep what an answer says about the node's own transactions, and
    /// correct a count that is behind them.
    private func note(_ result: Any, of method: String, params: [Any]) -> Any {
        guard let first = params.first as? String else { return result }
        switch method {
        case "eth_getTransactionReceipt":
            sent.noteReceipt(result, for: first)
            if result is NSNull { Task { await resend(first) } }
            return result
        case "eth_getTransactionCount":
            sent.noteAsked(for: first)
            guard let answered = Self.quantity(result) else { return result }
            let count = sent.count(answered, for: first)
            if count > answered { log.info("[Ant chain] transaction count \(answered) is behind, using \(count)") }
            return "0x" + String(count, radix: 16)
        default:
            return result
        }
    }

    /// Send a transaction that isn't mined once more, exactly as signed:
    /// it can't be mined twice. The light client is content when a single
    /// peer took it, and says nothing when its number was used already.
    private func resend(_ hash: String) async {
        guard let transaction = sent.takeForResending(hash: hash, after: Self.resendAfter) else { return }
        do {
            let receipt = try await router.rebroadcast(chainID: Self.chainID, rawTransaction: transaction.raw)
            sent.noteResent(hash: transaction.hash, refused: false)
            log.info("[Ant chain] sent \(receipt.hash, privacy: .public) again via \(receipt.source.rawValue, privacy: .public)")
        } catch {
            sent.noteResent(hash: transaction.hash, refused: Self.isRefusal(error))
            log.info("[Ant chain] sending \(transaction.hash, privacy: .public) again: \(Self.sanitize(ChainDataRouter.safeErrorMessage(Self.leaf(error))), privacy: .public)")
        }
    }

    /// Whether every server asked judged the transaction and turned it
    /// down. One that knows it already, or its number, may say so because
    /// it was sent before; one that failed may have taken it.
    static func isRefusal(_ error: Swift.Error) -> Bool {
        switch error as? WalletRPC.Error {
        case .allProvidersFailed(let errors)?: !errors.isEmpty && errors.allSatisfy(isRefusal)
        case .rpc(_, let message, _)?:
            message.range(
                of: "insufficient ?funds|underpriced|fee ?too ?low|block base fee|intrinsic gas|gas ?limit|invalid (sender|chain|signature|transaction)",
                options: [.regularExpression, .caseInsensitive]
            ) != nil
        case .insufficientFunds?: true
        default: false
        }
    }

    /// What became of the purchase the node tried since `start` and
    /// reported as failed. The node waits a minute for each receipt and
    /// then gives up, whatever happens later. `nil` when it saw everything
    /// it sent being mined, and its own error says what went wrong.
    func purchaseOutcome(since start: Date) async -> StoragePurchaseOutcome? {
        var isOpen = false, gaveUp = false
        for transaction in sent.sent where transaction.sentAt >= start {
            switch await fate(of: transaction.hash) {
            case .mined(let batchID, let succeeded):
                if transaction.isPurchase, succeeded { return .bought(batchID: batchID) }
                if transaction.succeeded == nil { gaveUp = true }
            case .open: isOpen = true
            case .dead: gaveUp = true
            }
        }
        return isOpen ? .open : gaveUp ? .notBought : nil
    }

    private enum Fate {
        case mined(batchID: String?, succeeded: Bool)
        case open
        case dead
    }

    private func fate(of hash: String) async -> Fate {
        var hasNoReceipt = false
        if sent[hash]?.succeeded == nil, let answer = await read("eth_getTransactionReceipt", [hash]) {
            sent.noteReceipt(answer, for: hash)
            hasNoReceipt = answer is NSNull
        }
        guard let transaction = sent[hash] else { return .open }
        if let succeeded = transaction.succeeded { return .mined(batchID: transaction.batchID, succeeded: succeeded) }
        if sent.isSuperseded(transaction) { return .dead }

        guard let sender = transaction.sender,
              let mined = Self.quantity(await read("eth_getTransactionCount", [sender, "latest"])) else { return .open }
        if mined > transaction.nonce {
            // The number is used. By this one, if only its receipt is late.
            guard hasNoReceipt, let since = sent.noteNumberUsed(hash: hash) else { return .open }
            return sent.elapsed(since: since) >= Self.receiptLag ? .dead : .open
        }
        // Not mined: help it along. It is dead only when no server takes
        // it and none has it waiting.
        await resend(hash)
        guard sent[hash]?.refused == true,
              let waiting = Self.quantity(await read("eth_getTransactionCount", [sender, "pending"])) else { return .open }
        return waiting > transaction.nonce ? .open : .dead
    }

    private func read(_ method: String, _ params: [Any]) async -> Any? {
        try? await router.request(chainID: Self.chainID, method: method, params: params, context: .wallet).result
    }

    private static func quantity(_ value: Any?) -> UInt64? {
        guard let text = value as? String, text.hasPrefix("0x") else { return nil }
        return UInt64(text.dropFirst(2), radix: 16)
    }

    /// Router options for ant's `eth_getLogs` (window-halving) scans.
    /// The RPC quorum answers every span it can: a log ant does not
    /// receive is the one failure it cannot detect (it re-reads every
    /// batch and chequebook it finds; a missing chequebook transfer would
    /// make it deploy a second one). Myotis serves no logs, and Colibri
    /// proves only the logs it returns, not that none are missing.
    ///
    /// The wallet scan's wider spans (a first scan, a catch-up after about
    /// 14 hours offline) go to the direct tier: only one keyless Gnosis RPC
    /// serves them, so no quorum can form, and window by window a first
    /// scan takes most of an hour. Every other scan stays the quorum's; the
    /// postage contract's whole history is also far too large to pass
    /// through here (`SwarmNode.unverifiedLogsRPC` reads it).
    /// Desktop `LOG_SCAN_ROUTER_OPTIONS` (freedom-browser #493, #1148).
    static func logScanOptions(params: [Any]) -> ChainDataRouter.Options {
        var options = ChainDataRouter.Options()
        options.background = true
        options.sources = isWalletScan(params) ? [.quorum, .direct] : [.quorum]
        options.quorumTimeout = logScanQuorumTimeout
        options.directTimeout = logScanQuorumTimeout
        options.rankError = { AntLogScanErrors.rank($0) }
        options.rangeCapOf = { AntLogScanErrors.rangeCap($0) }
        return options
    }

    /// xBZZ on Gnosis and ERC-20 `Transfer`: what ant's wallet scan reads.
    static let xbzzToken = "0xdbf3ea6f5bee45c02255b2c26a16f300502f68da"
    static let transferTopic = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

    /// The xBZZ transfers out of one wallet between two block numbers (the
    /// router can keep only a known span with the quorum), nothing wider.
    static func isWalletScan(_ params: [Any]) -> Bool {
        guard params.count == 1, let filter = params.first as? [String: Any],
              (filter["address"] as? String)?.lowercased() == xbzzToken,
              let topics = filter["topics"] as? [Any], topics.count == 2,
              (topics[0] as? String)?.lowercased() == transferTopic,
              LogScanRange.blockNumber(filter["fromBlock"]) != nil, LogScanRange.blockNumber(filter["toBlock"]) != nil,
              let from = topics[1] as? String else { return false }
        return from.count == 66 && from.hasPrefix("0x" + String(repeating: "0", count: 24))
    }

    // MARK: - Error mapping (desktop `antErrorReply`)

    struct ErrorReply: Equatable {
        let code: Int
        let message: String
        let data: String?
    }

    /// The JSON-RPC error ant receives for a failed routed request. Codes
    /// survive except `-32000`, which on the FFI transport means "can't
    /// serve, replay against the pinned URL" and is therefore never
    /// emitted for a genuine failure.
    static func errorReply(method: String, error: Swift.Error) -> ErrorReply {
        let leaf = Self.leaf(error)
        var code = -32002
        var data: String?
        var detail = Self.sanitize(ChainDataRouter.safeErrorMessage(leaf))
        var message: String?
        if let rpc = leaf as? WalletRPC.Error {
            switch rpc {
            case .rpc(let c, let m, let d):
                code = c
                detail = Self.sanitize(m)
                if let d, d.hasPrefix("0x"), d.count <= 256 * 1024, d.dropFirst(2).allSatisfy(\.isHexDigit) { data = d }
            case .insufficientFunds(let m):
                code = -32003
                detail = Self.sanitize(m)
            case .broadcastUncertain:
                message = "Broadcast outcome uncertain; reconcile the signed transaction"
            case .noProviders:
                detail = "no RPC providers configured"
            case .invalidResponse, .allProvidersFailed:
                break
            }
        } else if error is TimeoutError {
            detail = "request timed out"
        }
        if code == -32000 { code = -32002 }

        if method == "eth_getLogs" {
            let rank = AntLogScanErrors.rank(leaf)
            if rank == .timeout, !AntLogScanErrors.antShrinksOn(detail) {
                // A timeout ant cannot recognise must still make it halve
                // its window rather than give up.
                detail = "query timeout (\(detail))"
            } else if rank == .endpoint, AntLogScanErrors.antShrinksOn(detail),
                      !(leaf is WalletRPC.Error) || AntLogScanErrors.isEndpointLimit(detail) {
                // A throttle must not read as a range limit, or ant halves
                // and repeats the scan against the throttle.
                detail = "endpoint unavailable"
            }
        }
        let text = message ?? (code == 3 ? "Execution reverted" : "Chain request failed\(detail.isEmpty ? "" : ": \(detail)")")
        return ErrorReply(code: code, message: text, data: data)
    }

    /// The error worth reporting: the router's most useful failure sits
    /// first in `allProvidersFailed` (see `ErrorKeeper`).
    private static func leaf(_ error: Swift.Error) -> Swift.Error {
        if case .allProvidersFailed(let errors)? = error as? WalletRPC.Error, let first = errors.first {
            return leaf(first)
        }
        return error
    }

    /// Desktop `sanitizeErrorMessage`: no URLs (they may carry API keys),
    /// no control characters, bounded length.
    static func sanitize(_ message: String) -> String {
        var text = message.replacingOccurrences(
            of: #"\b[a-z][a-z0-9+.-]*://[^\s;,)]+"#, with: "[url]", options: [.regularExpression, .caseInsensitive]
        )
        text = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return String(text.prefix(maxErrorMessage))
    }

    // MARK: - JSON helpers

    /// A string (≤ 128) or an integer. JSON booleans also arrive as
    /// `NSNumber`, and `NSNumber(1) as? Bool` succeeds, so the boolean
    /// check has to look at the encoded type, not the value — ant's
    /// requests all carry `"id": 1`.
    static func validID(_ id: Any) -> Bool {
        if let s = id as? String { return s.count <= 128 }
        guard let n = id as? NSNumber, String(cString: n.objCType) != "c" else { return false }
        return n.doubleValue == n.doubleValue.rounded()
    }

    static func errorBody(id: Any, code: Int, message: String, data: String? = nil) -> [String: Any] {
        var error: [String: Any] = ["code": code, "message": message]
        if let data { error["data"] = data }
        return ["jsonrpc": "2.0", "id": id, "error": error]
    }

    static func encode(_ body: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private struct TimeoutError: Swift.Error {}

    private func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { @MainActor in try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw TimeoutError()
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }
}

private final class ResultBox: @unchecked Sendable {
    var value: String?
}

/// Desktop's `rankLogScanError` and its needle lists: how useful a failed
/// `eth_getLogs` attempt is to ant, whose scan halves its window only
/// when the error text matches `is_range_limit_error`'s needles.
enum AntLogScanErrors {
    /// Ant v0.5.45 `is_range_limit_error` (crates/ant-chain/src/discover.rs).
    static let shrinkNeedles = [
        "block range", "range", "more than", "exceed", "too large", "10000", "limit",
        "logs matched", "response size", "up to a", "query timeout", "too many results",
    ]
    static let timeoutText = #"time(?:d)?[\s-]?out"#
    static let rangeSizeText = #"(?:max(?:imum)?|allowed|permitted) (?:block )?range|exceeds? (?:the )?(?:block )?range|(?:block )?range (?:is |of )?(?:too\b|larger|greater|wider|bigger|longer|more than|limit|exceed|limited|capped|size|span)|(?:limited to|up to) (?:an? )?[\w,.]+ (?:blocks? )?range"#
    static let requestLimitText = #"too many (?:results|logs|blocks)|response size|logs? matched|(?:returned )?more than [\d,]+ (?:results|logs|blocks)|(?:max(?:imum)?|too many) (?:number of )?(?:results|logs|blocks)|result(?:s| set)? (?:size |limit|too large|exceed)"#
    static let endpointLimitText = #"\brate\b|rate[\s-]?limit|too many requests|\b429\b|quota|credits?\b|daily request|capacity|requests? (?:per|limit)|throttl"#
    static let endpointStateText = #"beyond (?:the )?(?:current |latest )?(?:executed )?(?:head|latest|chain)|(?:still |is )syncing|not (?:yet )?synced|head block|latest executed block"#

    /// The block-range cap an endpoint names when it refuses a log query,
    /// or nil when its reply names none (or is a throttle or a lagging
    /// endpoint, whose numbers say nothing about the range it serves). A
    /// cap on the number of results is not a block range. Measured
    /// wordings (desktop `BLOCK_RANGE_CAP_TEXT`, 2026-10-03): Nethermind
    /// "exceeds the maximum of 10000 blocks", publicnode "exceed maximum
    /// block range: 50000", dRPC "ranges over 10000 blocks are not
    /// supported", Alchemy-style "up to a 2K block range". Nethermind since
    /// November 2026 (publicnode): "reads 20481 blocks without the log
    /// index, over the maximum of 10000 per request".
    static let blockRangeCapText = [
        #"maximum of ([\d,]+)(k?) blocks?\b"#,
        #"max(?:imum)? (?:allowed )?block range(?: is)?:? ?([\d,]+)(k?)\b"#,
        #"(?:up to|limited to) an? ([\d,]+)(k?)[ -]?(?:blocks? )?range"#,
        #"ranges? (?:over|above|greater than|larger than|wider than) ([\d,]+)(k?) blocks?\b"#,
        #"\breads [\d,]+ blocks without the log index, over the maximum of ([\d,]+)(k?) per request\b"#,
    ]

    static func rangeCap(_ error: Swift.Error) -> Int? {
        guard case .rpc(_, let message, _)? = error as? WalletRPC.Error,
              !matches(endpointLimitText, message), !matches(endpointStateText, message) else { return nil }
        for pattern in blockRangeCapText {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
                  let digits = Range(match.range(at: 1), in: message) else { continue }
            let kilo = Range(match.range(at: 2), in: message).map { !message[$0].isEmpty } ?? false
            guard let base = Int(message[digits].replacingOccurrences(of: ",", with: "")) else { return nil }
            let (cap, overflow) = base.multipliedReportingOverflow(by: kilo ? 1_000 : 1)
            return !overflow && cap > 0 ? cap : nil
        }
        return nil
    }

    static func antShrinksOn(_ message: String) -> Bool {
        let lower = message.lowercased()
        return shrinkNeedles.contains { lower.contains($0) }
    }

    static func isEndpointLimit(_ message: String) -> Bool { matches(endpointLimitText, message) }

    static func rank(_ error: Swift.Error) -> ChainDataRouter.ErrorRank {
        let message = ChainDataRouter.safeErrorMessage(error)
        let coded: Bool
        switch error as? WalletRPC.Error {
        case .rpc?, .insufficientFunds?: coded = true
        default: coded = false
        }
        if error is ChainSourceDeadline || (error as? URLError)?.code == .timedOut
            || ChainDataRouter.failureKind(error) == .timeout || matches(timeoutText, message) {
            return .timeout
        }
        if !coded || matches(endpointLimitText, message) || matches(endpointStateText, message) {
            return .endpoint
        }
        if !antShrinksOn(message) { return .endpoint }
        return matches(rangeSizeText, message) || matches(requestLimitText, message) ? .request : .hint
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Just enough RLP to read the chain id and the signature presence off a
/// raw transaction, so the bridge broadcasts only signed Gnosis
/// transactions (desktop checks the same with ethers' `Transaction.from`).
enum SignedTransactionInspector {
    struct Fields: Equatable {
        let hash: String
        let chainID: Int
        let nonce: UInt64
        let to: String
        /// The called function: the data's first four bytes, as hex.
        let selector: String

        /// Whether it buys storage or adds to it on the postage contract.
        var isStoragePurchase: Bool {
            to == SwarmStorage.postageStamp.lowercased() && Self.purchases.contains(selector)
        }

        private static let purchases: Set<String> = [
            SwarmStorage.selector("createBatch(address,uint256,uint8,uint8,bytes32,bool)"),
            SwarmStorage.selector("topUp(bytes32,uint256)"),
        ]
    }

    /// The chain id of a *signed* transaction, or nil when the bytes are
    /// not a signed legacy (EIP-155) / 0x01 / 0x02 / 0x03 transaction.
    static func chainID(rawTransaction: String) -> Int? { fields(rawTransaction: rawTransaction)?.chainID }

    static func fields(rawTransaction: String) -> Fields? {
        guard let bytes = Data(hexString: rawTransaction), !bytes.isEmpty else { return nil }
        let first = bytes[bytes.startIndex]
        let items: [Data], chainID: Int?, nonce: Data, to: Data, data: Data
        if first <= 0x7f {
            // Typed envelope: [chainId, nonce, fees (one in 0x01, else two),
            // gas, to, value, data, …], signature the last three.
            let fees = first == 0x01 ? 1 : 2
            guard (0x01...0x03).contains(first), let list = RLP.decodeList(bytes.dropFirst()), list.count >= fees + 10 else { return nil }
            items = list
            chainID = integer(list[0])
            (nonce, to, data) = (list[1], list[fees + 3], list[fees + 5])
        } else {
            // Legacy: [nonce, gasPrice, gas, to, value, data, v, r, s]; EIP-155 v = chainId*2 + 35/36.
            guard let list = RLP.decodeList(bytes), list.count == 9, let v = integer(list[6]), v >= 35 else { return nil }
            items = list
            chainID = (v - 35) / 2
            (nonce, to, data) = (list[0], list[3], list[5])
        }
        guard isSigned(Array(items.suffix(2))), let chainID, let number = integer(nonce), number >= 0 else { return nil }
        return Fields(
            hash: "0x" + hex(bytes.web3.keccak256), chainID: chainID, nonce: UInt64(number),
            to: "0x" + hex(to), selector: hex(data.prefix(4))
        )
    }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private static func isSigned(_ rs: [Data]) -> Bool {
        rs.count == 2 && rs.allSatisfy { !$0.isEmpty && $0.contains { $0 != 0 } }
    }

    private static func integer(_ data: Data) -> Int? {
        guard data.count <= 8 else { return nil }
        return data.reduce(0) { $0 << 8 | Int($1) }
    }

    enum RLP {
        /// Decode one top-level RLP list into its raw items (nested lists
        /// are returned as their encoded bytes, which is all the
        /// inspector needs).
        static func decodeList(_ data: Data) -> [Data]? {
            guard let (payload, consumed) = decodeItem(data), consumed == data.count, payload.isList else { return nil }
            var items: [Data] = []
            var rest = payload.bytes
            while !rest.isEmpty {
                guard let (item, used) = decodeItem(rest) else { return nil }
                items.append(item.isList ? rest.prefix(used) : item.bytes)
                rest = rest.dropFirst(used)
            }
            return items
        }

        private struct Item {
            let bytes: Data
            let isList: Bool
        }

        private static func decodeItem(_ data: Data) -> (Item, Int)? {
            guard let prefix = data.first else { return nil }
            let d = Data(data)
            func slice(_ offset: Int, _ length: Int) -> Data? {
                guard offset + length <= d.count else { return nil }
                return d.subdata(in: offset..<(offset + length))
            }
            switch prefix {
            case 0x00...0x7f:
                return (Item(bytes: Data([prefix]), isList: false), 1)
            case 0x80...0xb7:
                let len = Int(prefix - 0x80)
                guard let bytes = slice(1, len) else { return nil }
                return (Item(bytes: bytes, isList: false), 1 + len)
            case 0xb8...0xbf:
                let lenLen = Int(prefix - 0xb7)
                guard let lenBytes = slice(1, lenLen), let len = length(lenBytes), let bytes = slice(1 + lenLen, len) else { return nil }
                return (Item(bytes: bytes, isList: false), 1 + lenLen + len)
            case 0xc0...0xf7:
                let len = Int(prefix - 0xc0)
                guard let bytes = slice(1, len) else { return nil }
                return (Item(bytes: bytes, isList: true), 1 + len)
            default:
                let lenLen = Int(prefix - 0xf7)
                guard let lenBytes = slice(1, lenLen), let len = length(lenBytes), let bytes = slice(1 + lenLen, len) else { return nil }
                return (Item(bytes: bytes, isList: true), 1 + lenLen + len)
            }
        }

        private static func length(_ bytes: Data) -> Int? {
            guard bytes.count <= 4 else { return nil }
            return bytes.reduce(0) { $0 << 8 | Int($1) }
        }
    }
}

private extension Data {
    init?(hexString: String) {
        var hex = hexString.hasPrefix("0x") ? String(hexString.dropFirst(2)) : hexString
        guard hex.count % 2 == 0, hex.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        while !hex.isEmpty {
            let pair = hex.prefix(2)
            hex = String(hex.dropFirst(2))
            bytes.append(UInt8(pair, radix: 16)!)
        }
        self.init(bytes)
    }
}
