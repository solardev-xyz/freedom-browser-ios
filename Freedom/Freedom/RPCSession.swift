import Foundation

enum RPCSession {
    // Dedicated session so browser page loads via URLSession.shared don't
    // contend with RPC legs for the global connection pool, and (more
    // importantly) our per-call timeout actually bites — URLSession.shared
    // caps the effective timeout at max(request, session default 60s),
    // silently ignoring shorter per-request values.
    nonisolated static let shared: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config)
    }()

    /// Pre-encoded JSON body POST with task-group timeout. Returns raw bytes —
    /// caller decodes.
    static func postBytes(url: URL, body: Data, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, response) = try await withTimeout(seconds: timeout) {
            try await shared.data(for: req)
        }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw RPCError.httpStatus(http.statusCode)
        }
        return data
    }

    /// Plain GET on the same session (an indexer's REST API); redirects
    /// are followed.
    static func getBytes(url: URL, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let request = req
        let (data, response) = try await withTimeout(seconds: timeout) {
            try await shared.data(for: request)
        }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            throw RPCError.httpStatus(http.statusCode)
        }
        return data
    }

    /// Bullet-proof per-call timeout via Task-group race: whichever of
    /// `work` and a sleep-and-throw task finishes first wins, the other
    /// gets cancelled. Avoids URLRequest/URLSession timeout gotchas.
    static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        _ work: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw URLError(.cancelled)
            }
            return first
        }
    }

    static let encoder = JSONEncoder()
    static let decoder = JSONDecoder()
}

enum RPCError: Error {
    case httpStatus(Int)
}
