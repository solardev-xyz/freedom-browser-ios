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

    /// The server wasn't reached at all, so it has seen nothing.
    struct NotReached: Error {}

    /// The largest answer to a name's lookup: 960 KiB in base64.
    static let maxNameAnswer = 720 << 10

    private let session: URLSession

    init(session: URLSession = CoreHTTP.session) {
        self.session = session
    }

    /// JSON-RPC, as ethers asks: at most 12 times, again after a 429.
    func rpc(_ server: URL, _ body: String, upTo limit: Int = Self.maxNameAnswer) async throws -> Reply {
        var url = server
        var last = Reply(status: 599, body: Data())
        for attempt in 0..<12 {
            let answer = try await exchange(.jsonRPC(body, to: url), upTo: limit)
            if let target = try redirect(answer, from: url, of: server) {
                url = target
            } else if answer.status == 429 {
                var delay = 250 * Int(Double.random(in: 0..<1) * Double(1 << attempt))
                if let asked = answer.header("Retry-After").flatMap({ Int($0) }), asked > 0 { delay = asked }
                try await Task.sleep(for: .milliseconds(delay))
            } else {
                return answer.reply
            }
            last = Reply(status: 599, body: answer.body, held: answer.held)
        }
        return last
    }

    /// JSON-RPC, asked once. An answer that isn't a success is its status
    /// only.
    func once(_ server: URL, _ body: String, upTo limit: Int) async throws -> Reply {
        var url = server
        for attempt in 0..<12 {
            let answer: Answer
            do {
                answer = try await exchange(.jsonRPC(body, to: url), upTo: limit) { (200..<300).contains($0) }
            } catch is NotReached where attempt > 0 {
                // The one that sent it on has seen it.
                throw CoreRefusal.network
            }
            guard let target = try redirect(answer, from: url, of: server) else { return answer.reply }
            url = target
        }
        return Reply(status: 599, body: Data())
    }

    /// Where an answer sends the request on to. That is followed on the
    /// configured server only: the user chose that one, not the one it
    /// points to.
    private func redirect(_ answer: Answer, from url: URL, of server: URL) throws -> URL? {
        guard [301, 302, 307, 308].contains(answer.status),
              let target = answer.header("Location").flatMap({ URL(string: $0) }), target.isHTTP,
              !(url.scheme?.lowercased() == "https" && target.scheme?.lowercased() == "http")
        else { return nil }
        guard target.host()?.lowercased() == server.host()?.lowercased() else { throw CoreRefusal.refused }
        return target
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
                exchange.wait(answer)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Collects one answer. A task that is cancelled early can be over
    /// before anyone waits for it, so the end is kept until then.
    private final class Exchange: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var answer: CheckedContinuation<Answer, Error>?
            var end: Result<Answer, Error>?
            var response: HTTPURLResponse?
            /// Whether a request went out, on whatever connection.
            var hasAsked = false
            var body = Data()
            var held = Held()
        }

        private let limit: Int
        private let wantsBody: @Sendable (Int) -> Bool
        private let state = Mutex(State())

        init(limit: Int, wantsBody: @escaping @Sendable (Int) -> Bool) {
            self.limit = limit
            self.wantsBody = wantsBody
        }

        func wait(_ answer: CheckedContinuation<Answer, Error>) {
            let end = state.withLock { state in
                if state.end == nil { state.answer = answer }
                return state.end
            }
            if let end { answer.resume(with: end) }
        }

        /// The first end counts.
        private func finish(_ end: Result<Answer, Error>) {
            let answer = state.withLock { state -> CheckedContinuation<Answer, Error>? in
                guard state.end == nil else { return nil }
                let answer = state.answer
                state = State(end: end)
                return answer
            }
            answer?.resume(with: end)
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
            state.withLock { $0.response = response }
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
            let refusal = state.withLock { state -> CoreRefusal? in
                guard state.end == nil else { return nil }
                guard state.body.count + data.count <= limit else { return .tooLarge }
                guard state.held.take(data.count) else { return .busy }
                state.body.append(data)
                return nil
            }
            guard let refusal else { return }
            finish(.failure(refusal))
            dataTask.cancel()
        }

        /// Comes before the end. The system asks again by itself where a
        /// connection it had kept turns out to be gone.
        func urlSession(_: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let hasAsked = metrics.transactionMetrics.contains { $0.requestStartDate != nil }
            state.withLock { $0.hasAsked = hasAsked }
        }

        func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                let isUntouched = task.response == nil && task.countOfBytesSent == 0
                    && state.withLock { $0.response == nil && !$0.hasAsked }
                let reason: any Error = switch (error as? URLError)?.code {
                case .cancelled: CancellationError()
                case .timedOut: CoreRefusal.timeout
                case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .notConnectedToInternet,
                     .secureConnectionFailed, .appTransportSecurityRequiresSecureConnection:
                    isUntouched ? NotReached() : CoreRefusal.network
                default: CoreRefusal.network
                }
                finish(.failure(reason))
            } else {
                let answer = state.withLock { state in
                    state.response.map {
                        Answer(status: $0.statusCode, body: state.body, held: state.held, response: $0)
                    }
                }
                finish(answer.map(Result.success) ?? .failure(CoreRefusal.network))
            }
        }
    }

    // MARK: - Memory

    /// Counts the bytes of answers in memory: a server may send as much as
    /// it likes, and many are asked at once. An answer counts until it is
    /// written into a reply to the engine. The session has a limit of its own
    /// for replies that wait to be sent. In between, a reply counts nowhere,
    /// and a gateway's answer doesn't until all of it is there.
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

    /// The server a user or a list of servers names, if it is one.
    init?(server text: String) {
        self.init(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard isHTTP else { return nil }
    }
}

nonisolated private extension URLRequest {
    static func jsonRPC(_ body: String, to url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }
}
