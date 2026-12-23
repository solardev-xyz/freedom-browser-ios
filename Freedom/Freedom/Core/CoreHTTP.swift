import CoreKit
import Foundation
import Synchronization

/// The exchanges the engine has the app make with a configured server
/// (freedom-core design 0004, Transport). The engine says what to ask and
/// judges the answer. It cancels what it no longer waits for, so nothing
/// here has a time limit of its own.
nonisolated struct CoreHTTP: Sendable {
    /// `{ status, body }`, the body in base64.
    struct Reply: Encodable, Sendable {
        private enum CodingKeys: CodingKey { case status, body }

        let status: Int
        let body: Data
        /// Counts the body for as long as this is there.
        var held: Held?
    }

    /// The largest answer to a name's lookup: 960 KiB in base64.
    static let maxNameAnswer = 720 << 10

    private let session: URLSession

    init(session: URLSession = CoreHTTP.session) {
        self.session = session
    }

    /// JSON-RPC, as ethers asks: at most 12 times, again after a 429.
    ///
    /// A redirect is followed on the configured server only. The user chose
    /// that server, not the one it points to.
    func rpc(_ server: URL, _ body: String, upTo limit: Int = Self.maxNameAnswer) async throws -> Reply {
        var url = server
        var last = Reply(status: 599, body: Data())
        for attempt in 0..<12 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
            let answer = try await exchange(request, upTo: limit)
            switch answer.status {
            case 301, 302, 307, 308:
                guard let target = answer.header("Location").flatMap({ URL(string: $0) }), target.isHTTP,
                      !(url.scheme?.lowercased() == "https" && target.scheme?.lowercased() == "http")
                else { return answer.reply }
                guard target.host()?.lowercased() == server.host()?.lowercased() else { throw CoreRefusal.refused }
                url = target
            case 429:
                var delay = 250 * Int(Double.random(in: 0..<1) * Double(1 << attempt))
                if let asked = answer.header("Retry-After").flatMap({ Int($0) }), asked > 0 { delay = asked }
                try await Task.sleep(for: .milliseconds(delay))
            default:
                return answer.reply
            }
            last = Reply(status: 599, body: answer.body, held: answer.held)
        }
        return last
    }

    /// A Tezos node's REST API. No redirect is followed.
    func tezos(
        _ server: URL, path: String, post body: String?, upTo limit: Int = Self.maxNameAnswer
    ) async throws -> Reply {
        guard let url = URL(string: server.absoluteString + path), url.host() == server.host() else {
            throw CoreRefusal.refused
        }
        var request = URLRequest(url: url)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let answer = try await exchange(request, upTo: limit) { (200..<300).contains($0) }
        if (300..<400).contains(answer.status), answer.header("Location") != nil { throw CoreRefusal.refused }
        return answer.reply
    }

    // MARK: - One exchange

    struct Answer: Sendable {
        let status: Int
        let body: Data
        fileprivate let held: Held?
        fileprivate let response: HTTPURLResponse

        var reply: Reply { Reply(status: status, body: body, held: held) }
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }
    }

    /// No cookies, credentials or cache.
    static let session = URLSession(configuration: configuration)

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 300
        return configuration
    }

    private func exchange(
        _ request: URLRequest, upTo limit: Int, wantsBody: @escaping @Sendable (Int) -> Bool = { _ in true }
    ) async throws -> Answer {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let exchange = Exchange(limit: limit, wantsBody: wantsBody)
        task.delegate = exchange
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer in
                exchange.answer = answer
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Collects one answer. Its state changes in the session's calls only,
    /// which come one after another, and before the first of them.
    private final class Exchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let limit: Int
        private let wantsBody: @Sendable (Int) -> Bool
        var answer: CheckedContinuation<Answer, Error>?
        private var response: HTTPURLResponse?
        private var body = Data()
        private var held = Held()

        init(limit: Int, wantsBody: @escaping @Sendable (Int) -> Bool) {
            self.limit = limit
            self.wantsBody = wantsBody
        }

        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _: URLSession, dataTask _: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let response = response as? HTTPURLResponse else {
                finish(.failure(CoreRefusal.network))
                return completionHandler(.cancel)
            }
            self.response = response
            if !wantsBody(response.statusCode) {
                finish(.success(Answer(status: response.statusCode, body: Data(), held: nil, response: response)))
                completionHandler(.cancel)
            } else if response.expectedContentLength > Int64(limit) {
                finish(.failure(CoreRefusal.tooLarge))
                completionHandler(.cancel)
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard answer != nil else { return }
            guard body.count + data.count <= limit else {
                finish(.failure(CoreRefusal.tooLarge))
                return dataTask.cancel()
            }
            guard held.take(data.count) else {
                finish(.failure(CoreRefusal.busy))
                return dataTask.cancel()
            }
            body.append(data)
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                let reason: any Error = switch (error as? URLError)?.code {
                case .cancelled: CancellationError()
                case .timedOut: CoreRefusal.timeout
                default: CoreRefusal.network
                }
                finish(.failure(reason))
            } else if let response {
                finish(.success(Answer(status: response.statusCode, body: body, held: held, response: response)))
            } else {
                finish(.failure(CoreRefusal.network))
            }
        }

        private func finish(_ result: Result<Answer, Error>) {
            answer?.resume(with: result)
            answer = nil
            body = Data()
            held = Held()
        }
    }

    // MARK: - Memory

    /// Counts the bytes of answers in memory, from when they arrive until
    /// the reply to the engine is written. A server may send as much as it
    /// likes, and many are asked at once.
    final class Held: Sendable {
        static let limit = 64 << 20
        private static let all = Mutex(0)
        private let mine = Mutex(0)

        /// Whether there is room for `count` more.
        func take(_ count: Int) -> Bool {
            let fits = Self.all.withLock { all in
                guard all + count <= Self.limit else { return false }
                all += count
                return true
            }
            if fits { mine.withLock { $0 += count } }
            return fits
        }

        deinit {
            let count = mine.withLock(\.self)
            Self.all.withLock { $0 -= count }
        }
    }
}

nonisolated extension URL {
    /// An absolute http(s) URL with a host: one a server can be asked at.
    var isHTTP: Bool {
        ["http", "https"].contains(scheme?.lowercased()) && host()?.isEmpty == false
    }
}
