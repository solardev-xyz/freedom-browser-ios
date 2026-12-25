import CoreKit
import Foundation
import Synchronization

/// The Swarm node's own HTTP API, on this phone. It is asked for what the
/// engine wants of it (freedom-core's design 0015, `shell.swarm_api`).
nonisolated struct SwarmGateway: Sendable {
    /// Why there is no answer, in the engine's words.
    enum Failure: String, Error, Sendable {
        /// Nothing was sent.
        case unreachable
        case error, aborted, busy, stopped
        case tooLarge = "too_large"
    }

    /// What an answer begins with.
    struct Head: Sendable {
        let status: Int
        let headers: [[String]]

        var isOK: Bool { (200..<300).contains(status) }
        /// The body's length, where the node says it.
        var length: Int? { headers.first { $0[0] == "content-length" }.flatMap { Int($0[1]) } }

        /// The engine reads these alone, and each only so long.
        private static let names = [
            "content-length", "content-type", "swarm-feed-index", "swarm-feed-index-next", "swarm-tag",
        ]

        init(_ response: HTTPURLResponse) throws {
            status = response.statusCode
            guard (100...599).contains(status) else { throw Failure.error }
            // The length would be that of the packed body.
            let isPacked = response.value(forHTTPHeaderField: "content-encoding") != nil
            headers = Self.names.compactMap { name in
                guard let value = response.value(forHTTPHeaderField: name), name != "content-length" || !isPacked else {
                    return nil
                }
                return [name, value]
            }
            guard headers.allSatisfy({ $0[1].utf8.count <= 1024 }) else { throw Failure.error }
        }

        /// The words that go with a status. Foundation keeps the node's to
        /// itself, and they are these.
        var reason: String {
            switch status {
            case 200: "OK"
            case 201: "Created"
            case 202: "Accepted"
            case 204: "No Content"
            case 206: "Partial Content"
            case 301: "Moved Permanently"
            case 302: "Found"
            case 304: "Not Modified"
            case 307: "Temporary Redirect"
            case 308: "Permanent Redirect"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 402: "Payment Required"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            case 408: "Request Timeout"
            case 409: "Conflict"
            case 410: "Gone"
            case 411: "Length Required"
            case 413: "Payload Too Large"
            case 415: "Unsupported Media Type"
            case 416: "Range Not Satisfiable"
            case 422: "Unprocessable Entity"
            case 429: "Too Many Requests"
            case 500: "Internal Server Error"
            case 501: "Not Implemented"
            case 502: "Bad Gateway"
            case 503: "Service Unavailable"
            case 504: "Gateway Timeout"
            default: ""
            }
        }
    }

    static let address = URL(string: "http://127.0.0.1:1633")!

    let address: URL
    private let session: URLSession

    init(address: URL = Self.address) {
        self.address = address
        let configuration = CoreHTTP.configuration
        configuration.httpMaximumConnectionsPerHost = 64
        session = URLSession(configuration: configuration)
    }

    /// `path` and `query` as they are asked for: the path is written for a
    /// URL already.
    func request(_ method: String, _ path: String, query: [[String]] = [], headers: [[String]] = []) throws -> URLRequest {
        let pairs = query.map { pair in
            pair.map { $0.addingPercentEncoding(withAllowedCharacters: .unreserved) ?? "" }.joined(separator: "=")
        }
        let target = path + (pairs.isEmpty ? "" : "?" + pairs.joined(separator: "&"))
        guard path.hasPrefix("/"), let url = URL(string: address.absoluteString + target, encodingInvalidCharacters: false),
              url.host() == address.host(), url.port == address.port else { throw Failure.error }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for header in headers {
            guard header.count == 2, header.joined().unicodeScalars.allSatisfy({ $0.value <= 0xFF }) else {
                throw Failure.error
            }
            request.setValue(header[1], forHTTPHeaderField: header[0])
        }
        return request
    }

    /// Asks for it. Letting go of the exchange before its end breaks it off.
    func send(_ request: URLRequest, upload: SwarmUpload? = nil) -> SwarmExchange {
        var request = request
        if let upload {
            request.setValue("\(upload.length)", forHTTPHeaderField: "Content-Length")
            request.httpBodyStream = upload.input
        }
        return SwarmExchange(session.dataTask(with: request))
    }
}

nonisolated private extension CharacterSet {
    static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
}

/// One request to the node, and its answer as it is read.
nonisolated final class SwarmExchange: Sendable {
    private let task: URLSessionDataTask
    private let answer: Answer

    fileprivate init(_ task: URLSessionDataTask) {
        self.task = task
        answer = Answer()
        task.delegate = answer
        task.resume()
    }

    deinit { task.cancel() }

    func cancel() { task.cancel() }

    /// Throws a `SwarmGateway.Failure`.
    func head() async throws -> SwarmGateway.Head {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer.wait(forHead: $0) }
        } onCancel: {
            task.cancel()
        }
    }

    /// The next piece of the body, or nil at the end.
    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer.wait(forPiece: $0, of: task) }
        } onCancel: {
            task.cancel()
        }
    }

    /// The whole body, which may have so many bytes. One that has more is
    /// `tooLarge`, or `cut` off there.
    func whole(upTo limit: Int, cut: Bool = false, into held: CoreHTTP.Held) async throws -> Data {
        var body = Data()
        while let piece = try await next() {
            if body.count + piece.count > limit {
                cancel()
                guard cut else { throw SwarmGateway.Failure.tooLarge }
                return body + piece.prefix(limit - body.count)
            }
            guard held.take(piece.count) else {
                cancel()
                throw SwarmGateway.Failure.busy
            }
            body.append(piece)
        }
        return body
    }

    /// What has arrived. The node waits while there is much that nobody has
    /// read yet.
    private final class Answer: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var head: Result<SwarmGateway.Head, Error>?
            var headWaits: CheckedContinuation<SwarmGateway.Head, Error>?
            var held = Data()
            var isPaused = false
            var end: Result<Void, Error>?
            var reader: CheckedContinuation<Data?, Error>?
        }

        private static let most = 256 << 10
        private let state = Mutex(State())

        func wait(forHead waiting: CheckedContinuation<SwarmGateway.Head, Error>) {
            let head = state.withLock { state in
                if state.head == nil { state.headWaits = waiting }
                return state.head
            }
            if let head { waiting.resume(with: head) }
        }

        func wait(forPiece reader: CheckedContinuation<Data?, Error>, of task: URLSessionDataTask) {
            let (piece, goesOn) = state.withLock { state -> (Result<Data?, Error>?, Bool) in
                if !state.held.isEmpty {
                    let piece = state.held
                    state.held = Data()
                    defer { state.isPaused = false }
                    return (.success(piece), state.isPaused)
                }
                if let end = state.end { return (end.map { nil }, false) }
                state.reader = reader
                return (nil, false)
            }
            if goesOn { task.resume() }
            if let piece { reader.resume(with: piece) }
        }

        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        /// What the node has begun to take can't be sent again.
        func urlSession(
            _: URLSession, task _: URLSessionTask, needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _: URLSession, dataTask _: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let head = Result { () throws -> SwarmGateway.Head in
                guard let response = response as? HTTPURLResponse else { throw SwarmGateway.Failure.error }
                return try SwarmGateway.Head(response)
            }
            begin(head)
            if case .success = head { completionHandler(.allow) } else { completionHandler(.cancel) }
        }

        private func begin(_ head: Result<SwarmGateway.Head, Error>) {
            let waiting = state.withLock { state -> CheckedContinuation<SwarmGateway.Head, Error>? in
                guard state.head == nil else { return nil }
                state.head = head
                defer { state.headWaits = nil }
                return state.headWaits
            }
            waiting?.resume(with: head)
        }

        func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let (reader, pauses) = state.withLock { state -> (CheckedContinuation<Data?, Error>?, Bool) in
                if let reader = state.reader {
                    state.reader = nil
                    return (reader, false)
                }
                state.held.append(data)
                guard state.held.count > Self.most, !state.isPaused else { return (nil, false) }
                state.isPaused = true
                return (nil, true)
            }
            if pauses { dataTask.suspend() }
            reader?.resume(returning: data)
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
            let end: Result<Void, Error> = error.map { .failure(Self.failure($0)) } ?? .success(())
            begin(.failure(error.map(Self.failure) ?? SwarmGateway.Failure.error))
            let reader = state.withLock { state in
                state.end = end
                defer { state.reader = nil }
                return state.reader
            }
            reader?.resume(with: end.map { nil })
        }

        private static func failure(_ error: Error) -> SwarmGateway.Failure {
            switch (error as? URLError)?.code {
            case .cancelled: .aborted
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet: .unreachable
            default: .error
            }
        }
    }
}

/// A body that goes to the node piece by piece, as far as the node takes it.
nonisolated final class SwarmUpload: NSObject, StreamDelegate, @unchecked Sendable {
    let length: Int
    let input: InputStream
    private let output: OutputStream
    /// Everything below is its own.
    private let queue = DispatchQueue(label: "swarm-upload")
    private var waiting: Waiting?
    private var isOver = false

    private struct Waiting {
        var piece: Data
        let written: CheckedContinuation<Void, Error>
    }

    init(length: Int) {
        self.length = length
        var ends: (InputStream?, OutputStream?)
        Stream.getBoundStreams(withBufferSize: 128 << 10, inputStream: &ends.0, outputStream: &ends.1)
        (input, output) = (ends.0!, ends.1!)
        super.init()
        output.delegate = self
        CFWriteStreamSetDispatchQueue(output, queue)
        output.open()
    }

    deinit {
        output.delegate = nil
        CFWriteStreamSetDispatchQueue(output, nil)
        output.close()
    }

    /// Returns when the node, or what is between, has it all.
    func write(_ piece: Data) async throws {
        guard !piece.isEmpty else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (written: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !isOver else {
                        written.resume(throwing: SwarmGateway.Failure.aborted)
                        return
                    }
                    waiting = Waiting(piece: piece, written: written)
                    pass()
                }
            }
        } onCancel: {
            stop()
        }
    }

    /// Nothing follows: all of it was written, or nobody wants it any more.
    func stop() { queue.async { self.end() } }

    private func end() {
        guard !isOver else { return }
        isOver = true
        output.delegate = nil
        CFWriteStreamSetDispatchQueue(output, nil)
        output.close()
        waiting?.written.resume(throwing: SwarmGateway.Failure.aborted)
        waiting = nil
    }

    private func pass() {
        while let waiting, output.hasSpaceAvailable {
            let count = waiting.piece.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
                output.write(bytes.bindMemory(to: UInt8.self).baseAddress!, maxLength: bytes.count)
            }
            guard count > 0 else { return end() }
            if count == waiting.piece.count {
                self.waiting = nil
                waiting.written.resume()
            } else {
                self.waiting!.piece.removeFirst(count)
            }
        }
    }

    func stream(_: Stream, handle event: Stream.Event) {
        switch event {
        case .hasSpaceAvailable: pass()
        case .errorOccurred, .endEncountered: end()
        default: break
        }
    }
}
