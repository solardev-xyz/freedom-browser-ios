@testable import Freedom
import Foundation
import web3

/// A Swarm that keeps its chunks in memory, under the addresses a real one
/// gives them. What is sent to a mailbox or by PSS comes out at once.
@MainActor
final class MemorySwarm {
    private var chunks: [String: Data] = [:]
    /// What is a whole tree of them.
    private var trees: [String: Data] = [:]
    /// Which mailbox, and what is in it.
    var arrived: (String, Data) -> Void = { _, _ in }

    func use(for node: ScriptedSwarm) {
        node.answers { exchange in
            guard try await self.serve(exchange) else { return try await ScriptedSwarm.node(exchange) }
        }
    }

    /// Whether it was for this.
    private func serve(_ exchange: ScriptedSwarm.Exchange) async throws -> Bool {
        let path = exchange.path.split(separator: "/").map(String.init)
        let json = ["Content-Type": "application/json"]
        switch (exchange.method, path.first, path.count) {
        case ("POST", "chunks", 1):
            let body = try await exchange.body()
            let reference = try keep(Data(body.prefix(8)), Data(body.dropFirst(8)))
            try await exchange.answer(201, json, #"{"reference":"\#(reference.web3.hexString.web3.noHexPrefix)"}"#)
        case ("GET", "chunks", 2):
            guard let chunk = chunks[path[1]] else { return false }
            try await exchange.answer(200, ["Content-Type": "binary/octet-stream"], chunk)
        case ("POST", "soc", 3):
            let body = try await exchange.body()
            let signature = exchange.target.components(separatedBy: "sig=").last!.prefix(130)
            let reference = Self.address(path[2], path[1])
            chunks[reference] = Data(hex: path[2])! + Data(hex: String(signature))! + body
            arrived("gsoc:\(reference)", Data(body.dropFirst(8)))
            try await exchange.answer(201, json, #"{"reference":"\#(reference)"}"#)
        case ("POST", "feeds", 3): try await exchange.answer(201, json, #"{"reference":"\#(Self.address(path[2], path[1]))"}"#)
        case ("GET", "feeds", 3):
            var index = 0
            while chunks[Self.update(path[2], path[1], index)] != nil { index += 1 }
            guard index > 0, let chunk = chunks[Self.update(path[2], path[1], index - 1)] else { return false }
            try await exchange.answer(200, [
                "Content-Type": "application/octet-stream", "Swarm-Feed-Index": Self.hex(index - 1),
                "Swarm-Feed-Index-Next": Self.hex(index),
            ], Data(chunk.dropFirst(32 + 65 + 8)))
        case ("POST", "bytes", 1):
            try await exchange.answer(201, json, #"{"reference":"\#(try keep(await exchange.body()))"}"#)
        case ("GET", "bytes", 2):
            guard let whole = trees[path[1]] else { return false }
            try await exchange.answer(200, ["Content-Type": "application/octet-stream"], whole)
        case ("POST", "pss", _):
            let body = try await exchange.body()
            arrived("pss:\(path[2])", body)
            try await exchange.answer(201, json, "{}")
        default: return false
        }
        return true
    }

    private func keep(_ span: Data, _ payload: Data) throws -> Data {
        guard !payload.isEmpty, payload.count <= 4096 else { throw CocoaError(.coderInvalidValue) }
        let address = (span + Self.root(of: payload)).web3.keccak256
        chunks[address.web3.hexString.web3.noHexPrefix] = span + payload
        return address
    }

    /// What a chunk's address is made of, with its length: the hash of its
    /// 4096 bytes, 32 at a time, in pairs.
    private static func root(of payload: Data) -> Data {
        let whole = payload + Data(count: 4096 - payload.count)
        var level = stride(from: 0, to: 4096, by: 32).map { Data(whole.dropFirst($0).prefix(32)) }
        while level.count > 1 {
            level = stride(from: 0, to: level.count, by: 2).map { (level[$0] + level[$0 + 1]).web3.keccak256 }
        }
        return level[0]
    }

    /// As a tree of chunks, each with the addresses of up to 128 below it.
    func keep(_ data: Data) throws -> String {
        func span(_ length: Int) -> Data { withUnsafeBytes(of: UInt64(length).littleEndian) { Data($0) } }
        func pieces(_ data: Data, of size: Int) -> [Data] {
            stride(from: 0, to: max(data.count, 1), by: size).map { Data(data.dropFirst($0).prefix(size)) }
        }
        var level = try pieces(data, of: 4096).map { (address: try keep(span($0.count), $0), length: $0.count) }
        while level.count > 1 {
            level = try stride(from: 0, to: level.count, by: 128).map { start in
                let below = level[start..<min(start + 128, level.count)]
                let length = below.reduce(0) { $0 + $1.length }
                guard below.count > 1 else { return below.first! }
                return (try keep(span(length), below.reduce(Data()) { $0 + $1.address }), length)
            }
        }
        let reference = level[0].address.web3.hexString.web3.noHexPrefix
        trees[reference] = data
        return reference
    }

    private static func hex(_ index: Int) -> String { String(format: "%016x", index) }

    private static func address(_ identifier: String, _ owner: String) -> String {
        (Data(hex: identifier)! + Data(hex: owner)!).web3.keccak256.web3.hexString.web3.noHexPrefix
    }

    private static func update(_ topic: String, _ owner: String, _ index: Int) -> String {
        address((Data(hex: topic)! + Data(hex: hex(index))!).web3.keccak256.web3.hexString.web3.noHexPrefix, owner)
    }
}
