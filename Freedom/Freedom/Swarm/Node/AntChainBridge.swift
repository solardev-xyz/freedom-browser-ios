import Foundation
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "AntChain")

/// Serves the embedded Swarm node's Gnosis JSON-RPC requests from the app's
/// chain data: desktop's `ant-chain-bridge.js` (PR #419) over ant's host
/// transport callback (`ant_set_chain_transport`, ant #77) instead of a
/// loopback HTTP endpoint.
///
/// Ant keeps issuing exactly the eight requests it always issued; this only
/// decides where they are answered: reads follow Gnosis's configured order,
/// signed transactions its order for sending. A read that no source answers
/// comes back as a JSON-RPC error, never as a fabricated empty result and
/// never as a `-32000` (ant's "coverage gap, ask the pinned URL instead"
/// signal — for a broadcast that would be a second send).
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
    nonisolated static let maxErrorMessage = 500

    private let chains: any ChainAccess

    init(chains: any ChainAccess) {
        self.chains = chains
    }

    /// The closure `SwarmNode.chainTransport` takes. Blocks the calling
    /// (non-main) thread until there is an answer.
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

    private struct Request: Decodable {
        let jsonrpc: String
        let id: JSONValue
        let method: String?
        let params: [JSONValue]

        /// A string (≤ 128) or an integer.
        var hasValidID: Bool {
            switch id {
            case .string(let text): text.count <= 128
            case .number(let number): number == number.rounded()
            default: false
            }
        }
    }

    /// One JSON-RPC request in, one response body out.
    func serve(_ raw: String) async -> String? {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: Data(raw.utf8)) else {
            return Self.reply(.null, ErrorReply(code: -32700, message: "Invalid JSON"))
        }
        guard case .object = json, let request = try? JSONDecoder().decode(Request.self, from: Data(raw.utf8)),
              request.jsonrpc == "2.0", request.hasValidID else {
            return Self.reply(.null, ErrorReply(code: -32600, message: "Single JSON-RPC request with id and params required"))
        }
        let method = request.method ?? ""
        do {
            let result: Data
            let source: String
            switch method {
            // The bridge serves one chain, so it answers the chain id itself.
            // ant v0.5.58+ keys its saved wallet scan by it and asks first; a
            // refusal fails the scan before any log is read (desktop #508).
            case "eth_chainId":
                (result, source) = (Data("\"0x\(String(Self.chainID, radix: 16))\"".utf8), "the app")
            case Self.broadcastMethod:
                guard request.params.count == 1, let transaction = request.params[0].string,
                      SignedTransactionInspector.chainID(rawTransaction: transaction) == Self.chainID else {
                    return Self.reply(request.id, ErrorReply(code: -32602, message: "Expected a signed Gnosis transaction"))
                }
                let sent = try await chains.send(transaction, chainID: Self.chainID)
                guard sent.isCertain else { return Self.reply(request.id, Self.uncertain) }
                (result, source) = (Data("\"\(sent.hash)\"".utf8), "broadcast")
            case _ where Self.readMethods.contains(method):
                let answer = try await chains.read(Self.ask(method, request.params))
                (result, source) = (answer.json, answer.source.rawValue)
            default:
                return Self.reply(request.id, ErrorReply(code: -32601, message: "Method not available to Ant"))
            }
            guard result.count <= Self.maxResponseBytes else {
                return Self.reply(request.id, ErrorReply(code: -32002, message: "Chain response exceeds bridge limit"))
            }
            log.info("[Ant chain] \(method, privacy: .public) via \(source, privacy: .public)")
            return Self.reply(request.id, "result", result)
        } catch {
            let reply = Self.errorReply(method: method, error: error)
            log.warning("[Ant chain] \(method, privacy: .public) failed (\(reply.code))")
            return Self.reply(request.id, reply)
        }
    }

    /// Ant's polling must not queue ahead of what the user waits for.
    ///
    /// For `eth_getLogs`, the RPC quorum answers every span it can: a log ant
    /// does not receive is the one failure it cannot detect (it re-reads every
    /// batch and chequebook it finds; a missing chequebook transfer would make
    /// it deploy a second one).
    ///
    /// The wallet scan's wider spans (a first scan, a catch-up after about 14
    /// hours offline) may go to one server: only one keyless Gnosis RPC serves
    /// them, so no quorum can form, and window by window a first scan takes
    /// most of an hour. Every other scan stays the quorum's; the postage
    /// contract's whole history is also far too large to pass through here
    /// (`SwarmNode.unverifiedLogsRPC` reads it).
    static func ask(_ method: String, _ params: [JSONValue]) -> ChainAsk {
        var ask = ChainAsk(chainID: chainID, method: method, params: params, isBackground: true)
        if method == "eth_getLogs" {
            ask.isSwarmLogScan = true
            if !isWalletScan(params) { ask.excluded = [.direct] }
        }
        return ask
    }

    /// xBZZ on Gnosis and ERC-20 `Transfer`: what ant's wallet scan reads.
    static let xbzzToken = "0xdbf3ea6f5bee45c02255b2c26a16f300502f68da"
    static let transferTopic = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"

    /// The xBZZ transfers out of one wallet between two block numbers (only a
    /// known span can be kept with the quorum), nothing wider.
    static func isWalletScan(_ params: [JSONValue]) -> Bool {
        guard params.count == 1, let filter = params.first,
              filter["address"]?.string?.lowercased() == xbzzToken,
              case .array(let topics)? = filter["topics"], topics.count == 2,
              topics[0].string?.lowercased() == transferTopic,
              filter["fromBlock"]?.string.flatMap(Hex.int) != nil, filter["toBlock"]?.string.flatMap(Hex.int) != nil,
              let from = topics[1].string else { return false }
        return from.count == 66 && from.hasPrefix("0x" + String(repeating: "0", count: 24))
    }

    // MARK: - Replies (desktop `antErrorReply`)

    nonisolated struct ErrorReply: Encodable, Equatable {
        let code: Int
        let message: String
        var data: String?
    }

    /// Ant looks for the transaction then, and doesn't make another one.
    private static let uncertain = ErrorReply(
        code: -32002, message: "Broadcast outcome uncertain; reconcile the signed transaction"
    )

    /// The JSON-RPC error ant receives for a failed request. Codes survive
    /// except `-32000`, which on the FFI transport means "can't serve, replay
    /// against the pinned URL" and is therefore never emitted for a genuine
    /// failure.
    nonisolated static func errorReply(method: String, error: Swift.Error) -> ErrorReply {
        let failure = error as? ChainFailure ?? ChainFailure(message: "")
        let code = failure.code ?? -32002
        var detail = sanitize(failure.message)
        if method == "eth_getLogs" { detail = AntLogScanErrors.detail(detail, of: failure) }
        var data = failure.data?.string
        if let hex = data, !hex.hasPrefix("0x") || hex.count > 256 * 1024 || !hex.dropFirst(2).allSatisfy(\.isHexDigit) {
            data = nil
        }
        return ErrorReply(
            code: code == -32000 ? -32002 : code,
            message: code == 3 ? "Execution reverted" : "Chain request failed\(detail.isEmpty ? "" : ": \(detail)")",
            data: data
        )
    }

    /// Desktop `sanitizeErrorMessage`: no URLs (they may carry API keys),
    /// no control characters, bounded length.
    nonisolated static func sanitize(_ message: String) -> String {
        var text = message.replacingOccurrences(
            of: #"\b[a-z][a-z0-9+.-]*://[^\s;,)]+"#, with: "[url]", options: [.regularExpression, .caseInsensitive]
        )
        text = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return String(text.prefix(maxErrorMessage))
    }

    private static func reply(_ id: JSONValue, _ error: ErrorReply) -> String? {
        (try? JSONEncoder().encode(error)).flatMap { reply(id, "error", $0) }
    }

    /// `value` is JSON already, and may be megabytes of it.
    private static func reply(_ id: JSONValue, _ member: String, _ value: Data) -> String? {
        guard let id = try? JSONEncoder().encode(id) else { return nil }
        return String(
            validating: Data(#"{"jsonrpc":"2.0","id":"#.utf8) + id + Data(",\"\(member)\":".utf8) + value + Data("}".utf8),
            as: UTF8.self
        )
    }
}

private final class ResultBox: @unchecked Sendable {
    var value: String?
}

/// What ant makes of a failed log scan: it halves its window only when the
/// error's text matches `is_range_limit_error`'s needles
/// (crates/ant-chain/src/discover.rs, ant v0.5.80). freedom-core ranks the
/// sources' errors by the same rules and hands on the most useful one.
nonisolated enum AntLogScanErrors {
    private static let rateLimitNeedles = [
        "rate limit", "rate-limit", "ratelimit", "rate limited", "too many requests",
        "request rate", "requests per", "per second", "request limit",
    ]
    private static let shrinkNeedles = [
        "block range", "range", "more than", "exceed", "too large", "10000", "limit",
        "logs matched", "response size", "up to a", "query timeout", "too many results",
    ]
    private static let timeoutText = #"time(?:d)?[\s-]?out"#
    private static let endpointLimitText = #"\brate\b|rate[\s-]?limit|too many requests|\b429\b|quota|credits?\b|daily request|capacity|requests? (?:per|limit)|throttl"#

    static func antShrinksOn(_ message: String) -> Bool {
        let lower = message.lowercased()
        return !rateLimitNeedles.contains(where: lower.contains) && shrinkNeedles.contains(where: lower.contains)
    }

    /// The text ant gets, so that it halves its window when that can help
    /// and only then.
    static func detail(_ detail: String, of failure: ChainFailure) -> String {
        if failure.isTimeout || matches(timeoutText, detail) {
            // Whatever the source called it.
            if antShrinksOn(detail) { return detail }
            let named = "query timeout (\(detail))"
            return antShrinksOn(named) ? named : "query timeout"
        }
        // A throttle must not read as a range limit, or ant halves and
        // repeats the scan against the throttle. Neither may a failure that
        // isn't a server's answer.
        if antShrinksOn(detail), failure.code == nil || matches(endpointLimitText, detail) { return "endpoint unavailable" }
        return detail
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Just enough RLP to read the chain id and the signature presence off a
/// raw transaction, so the bridge broadcasts only signed Gnosis
/// transactions (desktop checks the same with ethers' `Transaction.from`).
enum SignedTransactionInspector {
    /// The chain id of a *signed* transaction, or nil when the bytes are
    /// not a signed legacy (EIP-155) / 0x01 / 0x02 / 0x03 transaction.
    static func chainID(rawTransaction: String) -> Int? {
        guard let bytes = Data(hexString: rawTransaction), !bytes.isEmpty else { return nil }
        let first = bytes[bytes.startIndex]
        if first <= 0x7f {
            // Typed envelope: chainId is the first list item, signature the last three.
            guard (0x01...0x03).contains(first),
                  let items = RLP.decodeList(bytes.dropFirst()),
                  items.count >= 4, isSigned(Array(items.suffix(2))) else { return nil }
            return integer(items[0])
        }
        // Legacy: [nonce, gasPrice, gas, to, value, data, v, r, s]; EIP-155 v = chainId*2 + 35/36.
        guard let items = RLP.decodeList(bytes), items.count == 9, isSigned(Array(items.suffix(2))),
              let v = integer(items[6]), v >= 35 else { return nil }
        return (v - 35) / 2
    }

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
