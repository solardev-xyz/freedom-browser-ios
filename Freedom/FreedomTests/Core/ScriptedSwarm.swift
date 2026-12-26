@testable import Freedom
import Foundation
import Network
import Synchronization
import web3
import XCTest

/// A Swarm node's HTTP API on this Mac, which does what a test says: it can
/// answer before it has read everything, send a piece at a time, and break
/// off.
nonisolated final class ScriptedSwarm: Sendable {
    typealias Serve = @Sendable (Exchange) async throws -> Void

    private let listener: NWListener
    private let serve = Mutex<Serve>(ScriptedSwarm.node)
    private let targets = Mutex<[String]>([])

    var address: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)")! }
    /// What it was asked for, with the method before it.
    var seen: [String] { targets.withLock(\.self) }

    init() async throws {
        let options = NWParameters.tcp
        options.requiredInterfaceType = .loopback
        listener = try NWListener(using: options)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .global())
            Task { await self?.serve(connection) }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                done.resume()
            }
            listener.start(queue: .global())
        }
    }

    deinit { listener.cancel() }

    func stop() { listener.cancel() }
    func answers(_ serve: @escaping Serve) { self.serve.withLock { $0 = serve } }

    private func serve(_ connection: NWConnection) async {
        guard let exchange = try? await Exchange(connection) else { return connection.cancel() }
        targets.withLock { $0.append("\(exchange.method) \(exchange.target)") }
        do {
            try await serve.withLock(\.self)(exchange)
            try await exchange.end()
        } catch {
            exchange.breakOff()
        }
    }

    /// One request, and what is said to it.
    final class Exchange: Sendable {
        let method, target: String
        let headers: [String: String]
        private let connection: NWConnection
        private let held: Mutex<Data>
        private let left: Mutex<Int>

        var path: String { String(target.prefix { $0 != "?" }) }

        fileprivate init(_ connection: NWConnection) async throws {
            self.connection = connection
            var bytes = Data()
            let end = Data("\r\n\r\n".utf8)
            while bytes.range(of: end) == nil { bytes += try await Self.read(connection) }
            let split = bytes.range(of: end)!
            let lines = String(decoding: bytes[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let words = lines[0].split(separator: " ").map(String.init)
            (method, target) = (words[0], words[1])
            headers = Dictionary(lines.dropFirst().map { line in
                let parts = line.split(separator: ":", maxSplits: 1)
                return (parts[0].lowercased(), parts[1].trimmingCharacters(in: .whitespaces))
            }) { $1 }
            held = Mutex(Data(bytes[split.upperBound...]))
            left = Mutex(headers["content-length"].flatMap { Int($0) } ?? 0)
        }

        private static func read(_ connection: NWConnection) async throws -> Data {
            try await withCheckedThrowingContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, error in
                    if let data, !data.isEmpty { done.resume(returning: data) } else {
                        done.resume(throwing: error ?? URLError(.networkConnectionLost))
                    }
                }
            }
        }

        /// The next piece of the body, or nil at its end.
        func next() async throws -> Data? {
            guard left.withLock(\.self) > 0 else { return nil }
            var piece = held.withLock { held in
                defer { held = Data() }
                return held
            }
            if piece.isEmpty { piece = try await Self.read(connection) }
            left.withLock { $0 -= piece.count }
            return piece
        }

        func body() async throws -> Data {
            var body = Data()
            while let piece = try await next() { body += piece }
            return body
        }

        /// `length` is what is said, whatever then comes. Nil says nothing.
        func begin(_ status: Int = 200, _ headers: [String: String] = [:], length: Int?) async throws {
            var lines = ["HTTP/1.1 \(status) Whatever", "Connection: close"]
            lines += headers.map { "\($0): \($1)" }
            if let length { lines.append("Content-Length: \(length)") }
            try await write(Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
        }

        func write(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                })
            }
        }

        func answer(_ status: Int = 200, _ headers: [String: String] = [:], _ body: String = "{}") async throws {
            try await answer(status, headers, Data(body.utf8))
        }

        func answer(_ status: Int, _ headers: [String: String], _ body: Data) async throws {
            try await begin(status, headers, length: body.count)
            try await write(body)
        }

        fileprivate func end() async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    done.resume()
                })
            }
        }

        func breakOff() { connection.forceCancel() }
    }

    // MARK: - A node in good order

    static let batch = String(repeating: "a1", count: 32)
    private static let stamp = """
    {"batchID":"\(batch)","utilization":0,"usable":true,"label":"freedom","depth":22,"amount":"100000000000",\
    "bucketDepth":16,"blockNumber":1000,"immutableFlag":true,"exists":true,"batchTTL":864000}
    """
    static let reference = String(repeating: "c2", count: 32)
    /// The curve's own point, so of the key 1.
    static let publicKey = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    static let owner = "0x6Fac4D18c912343BF86fa7049364Dd4E424Ab9C0"

    /// Where a chunk of somebody's own is, `/soc/<owner>/<id>`.
    private static func chunkAddress(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard parts.count == 3, parts[0] == "soc", let owner = parts[1].description.web3.hexData,
              let id = parts[2].description.web3.hexData else { return nil }
        return (id + owner).web3.keccak256.web3.hexString.web3.noHexPrefix
    }

    /// Storage for a few GB. Whatever is uploaded gets one reference, but for
    /// a chunk of somebody's own.
    static let node: Serve = { exchange in
        switch (exchange.method, exchange.path) {
        case ("GET", "/stamps"):
            try await exchange.answer(200, ["Content-Type": "application/json"], #"{"stamps":[\#(stamp)]}"#)
        case ("GET", "/stamps/\(batch)"):
            try await exchange.answer(200, ["Content-Type": "application/json"], stamp)
        case ("GET", "/addresses"):
            try await exchange.answer(200, ["Content-Type": "application/json"], """
            {"overlay":"\(String(repeating: "0a", count: 32))","underlay":[],"ethereum":"\(owner)",\
            "publicKey":"\(publicKey)","pssPublicKey":"\(publicKey)"}
            """)
        case ("GET", "/node"): try await exchange.answer(200, [:], #"{"beeMode":"light"}"#)
        case ("POST", let path):
            _ = try await exchange.body()
            try await exchange.answer(
                201, ["Content-Type": "application/json", "Swarm-Tag": "7"],
                #"{"reference":"\#(chunkAddress(path) ?? reference)"}"#
            )
        default: try await exchange.answer(404, ["Content-Type": "application/json"], #"{"code":404,"message":"Not Found"}"#)
        }
    }
}
