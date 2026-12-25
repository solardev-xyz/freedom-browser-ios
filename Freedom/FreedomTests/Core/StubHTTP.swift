@testable import Freedom
import Foundation

/// Answers the engine's requests to servers without a network. One at a time
/// is in use.
nonisolated final class StubHTTP: URLProtocol, @unchecked Sendable {
    struct Answer: Sendable {
        /// Nil: it breaks off before it says anything.
        var status: Int? = 200
        var breaksOff: URLError.Code?
        var headers: [String: String] = [:]
        var chunks: [Data] = []

        /// Without a type the system holds an answer back until it has seen
        /// enough of it to guess one.
        init(
            _ status: Int = 200, _ body: String = "", headers: [String: String] = ["Content-Type": "application/json"]
        ) {
            (self.status, self.headers, chunks) = (status, headers, [Data(body.utf8)])
        }
    }

    typealias Server = @Sendable (URLRequest, _ body: Data) async -> Answer?

    nonisolated(unsafe) private static var server: Server?
    private var work: Task<Void, Never>?

    /// A client for which `server` is the whole network. Nil is no answer:
    /// the connection fails.
    static func client(_ server: @escaping Server) -> CoreHTTP {
        self.server = server
        let configuration = CoreHTTP.configuration
        configuration.protocolClasses = [StubHTTP.self]
        return CoreHTTP(session: URLSession(configuration: configuration))
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        work = Task { [self] in
            let answer = await Self.server?(request, request.sentBody)
            guard !Task.isCancelled else { return }
            guard let answer else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            if let status = answer.status {
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil, headerFields: answer.headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for chunk in answer.chunks { client?.urlProtocol(self, didLoad: chunk) }
            }
            if let code = answer.breaksOff {
                client?.urlProtocol(self, didFailWithError: URLError(code))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() { work?.cancel() }
}

nonisolated private extension URLRequest {
    /// A protocol sees a body as a stream.
    var sentBody: Data {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
        return body
    }
}
