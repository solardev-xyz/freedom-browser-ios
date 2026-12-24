import BigInt
import Foundation

/// Thin HTTP client for the embedded Bee node's REST API on
/// `127.0.0.1:1633`. Reads + a small set of writes the user explicitly
/// triggers (stamp purchase). What websites ask for goes through the engine
/// (`SwarmPages`).
struct BeeAPIClient {
    static let baseURL = URL(string: "http://127.0.0.1:1633")!

    enum Error: Swift.Error, Equatable, LocalizedError {
        case notRunning           // network refused (bee not up)
        case notFound             // 404
        case transient(Int)       // 5xx, retryable
        /// Any other 4xx: bee's own message (`{"message": …}`), the
        /// body text, or the status when the body is empty.
        case rejected(status: Int, message: String)
        case malformedResponse    // body wasn't JSON or missing fields
        case timedOut             // no answer within the request timeout

        var errorDescription: String? {
            switch self {
            case .notRunning: "The Swarm node isn't running."
            case .notFound: "Not found on the Swarm node."
            case .transient(let status): "The Swarm node is busy (HTTP \(status)). Try again shortly."
            case .rejected(_, let message): message
            case .malformedResponse: "The Swarm node returned an unexpected response."
            case .timedOut: "The Swarm node didn't answer in time."
            }
        }

        /// Build the `.rejected` case for a 4xx: bee answers with a JSON
        /// `{"code": 400, "message": "…"}` body on nearly every route.
        static func rejection(status: Int, body: Data) -> Error {
            if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let message = object["message"] as? String, !message.isEmpty {
                return .rejected(status: status, message: message)
            }
            let text = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .rejected(status: status, message: text.isEmpty ? "The Swarm node rejected the request (HTTP \(status))." : text)
        }
    }

    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    /// Bee endpoints return flat dicts. Wrapper objects (e.g. `/stamps`
    /// returning `{stamps: [...]}`) are handled by the caller casting
    /// the wrapped value out of the dict.
    func getJSON(_ path: String) async throws -> [String: Any] {
        let (data, _) = try await sendData(path: path, method: "GET", timeout: 60)
        return try Self.parseDict(data)
    }

    /// `GET /feeds/{owner}/{topic}` with optional `?index=...`. Returns
    /// the SOC payload bytes plus the bee-supplied feed-index headers
    /// (16-char hex; `Swarm-Feed-Index-Next` only present on
    /// latest-update reads, never on a specific-index read). 404 maps to
    /// `Error.notFound`; `cannotConnectToHost` etc. propagate as
    /// `Error.notRunning`.
    func getFeedPayload(
        owner: String, topic: String, index: UInt64? = nil
    ) async throws -> FeedReadResult {
        let path = "/feeds/\(owner)/\(topic)"
        // Bee encodes the FeedIndex (`bytes(8)`) as 16-char zero-padded
        // lowercase hex. `%016x` produces exactly that.
        let query: [String: String] = index.map { ["index": String(format: "%016x", $0)] } ?? [:]
        let (data, headers) = try await sendData(
            path: path, query: query, method: "GET", timeout: 60
        )
        guard let indexHex = headers["swarm-feed-index"],
              let parsedIndex = UInt64(indexHex, radix: 16) else {
            throw Error.malformedResponse
        }
        let nextIndex = headers["swarm-feed-index-next"].flatMap { UInt64($0, radix: 16) }
        return FeedReadResult(payload: data, index: parsedIndex, nextIndex: nextIndex)
    }

    struct FeedReadResult: Equatable {
        let payload: Data
        let index: UInt64
        let nextIndex: UInt64?
    }

    /// `GET /bytes/{reference}` — bee walks the BMT tree from the
    /// root reference and returns the original byte stream.
    func downloadBytes(reference: String) async throws -> Data {
        let (data, _) = try await sendData(
            path: "/bytes/\(reference)",
            method: "GET", timeout: 60
        )
        return data
    }

    /// `PATCH /stamps/topup/{batchID}/{additionalAmount}` — adds amount
    /// to an existing batch's prepayment, extending its TTL. Bee blocks
    /// the response until the chain tx confirms (~30 s on Gnosis, but
    /// can stretch to minutes — same 5 min budget as the buy POST).
    func topUpStamp(batchID: String, additionalAmount: BigUInt) async throws {
        _ = try await sendData(
            path: "/stamps/topup/\(batchID)/\(additionalAmount)",
            method: "PATCH", timeout: 300
        )
    }

    /// `PATCH /stamps/dilute/{batchID}/{newDepth}` — increases a batch's
    /// depth (capacity). **Bee gotcha**: `newDepth` is the absolute new
    /// depth, not a delta. Bee charges the chequebook
    /// `(2^newDepth − 2^oldDepth) × oldAmount` automatically — caller
    /// doesn't pass an amount. Same 5 min chain-confirm budget as
    /// `topUpStamp`.
    func diluteStamp(batchID: String, newDepth: Int) async throws {
        _ = try await sendData(
            path: "/stamps/dilute/\(batchID)/\(newDepth)",
            method: "PATCH", timeout: 300
        )
    }

    /// Returns response data plus headers (lowercased keys for case-
    /// insensitive lookup). Header access is needed by `getFeedPayload`
    /// which carries indices in `Swarm-Feed-Index` / `…-Next`; JSON
    /// callers ignore the second tuple value.
    private func sendData(
        path: String,
        query: [String: String] = [:],
        method: String,
        timeout: TimeInterval
    ) async throws -> (Data, [String: String]) {
        let baseWithPath = Self.baseURL.appendingPathComponent(path)
        guard var components = URLComponents(url: baseWithPath, resolvingAgainstBaseURL: false) else {
            throw Error.malformedResponse
        }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw Error.malformedResponse }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw Error.malformedResponse
            }
            switch http.statusCode {
            case 200..<300:
                var headers: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    if let k = key as? String, let v = value as? String {
                        headers[k.lowercased()] = v
                    }
                }
                return (data, headers)
            case 404: throw Error.notFound
            case 400..<500: throw Error.rejection(status: http.statusCode, body: data)
            case 500..<600: throw Error.transient(http.statusCode)
            default: throw Error.malformedResponse
            }
        } catch let error as Error {
            throw error
        } catch let error as URLError where error.code == .cannotConnectToHost
                                           || error.code == .networkConnectionLost {
            throw Error.notRunning
        } catch let error as URLError where error.code == .timedOut {
            throw Error.timedOut
        } catch {
            throw Error.malformedResponse
        }
    }

    private static func parseDict(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            throw Error.malformedResponse
        }
        return dict
    }

    /// Bee returns numeric fields as either JSON number (most cases) or
    /// string (some legacy/big-int fields) depending on version. Both
    /// shapes route through this helper so callers can pull `Int` out of
    /// `[String: Any]` without per-call duck-typing.
    static func intFromAnyJSON(_ value: Any?) -> Int? {
        guard let value else { return nil }
        if let int = value as? Int { return int }
        if let int64 = value as? Int64 { return Int(int64) }
        if let double = value as? Double { return Int(double) }
        if let string = value as? String { return Int(string) }
        return nil
    }
}
