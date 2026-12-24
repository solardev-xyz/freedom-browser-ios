@testable import Freedom
import XCTest

@MainActor
final class SwarmManifestFileTests: XCTestCase {
    private var node: ScriptedSwarm!
    private static let site = String(repeating: "ab", count: 32)

    override func setUp() async throws { node = try await ScriptedSwarm() }
    override func tearDown() async throws { node.stop() }

    private func file() -> SwarmManifestFile {
        SwarmManifestFile(
            resolve: { name in
                guard name != "none.eth" else { throw URLError(.cannotFindHost) }
                return name == "app.eth" ? Self.site : nil
            },
            gateway: SwarmGateway(address: node.address)
        )
    }

    func testItIsReadAsThePagesAre() async throws {
        node.answers { try await $0.answer(200, [:], "{}") }
        for address in ["bzz://\(Self.site)/swarm-manifest.json", "bzz://app.eth/swarm-manifest.json"] {
            let (status, body) = try await file().read(URL(string: address)!)
            XCTAssertEqual(status, 200)
            XCTAssertEqual(String(decoding: body, as: UTF8.self), "{}")
        }
        XCTAssertEqual(node.seen, Array(repeating: "GET /bzz/\(Self.site)/swarm-manifest.json", count: 2))
    }

    func testNoneIsAnAnswer() async throws {
        node.answers { try await $0.answer(404, [:], "whatever it says") }
        let (status, body) = try await file().read(URL(string: "bzz://app.eth/swarm-manifest.json")!)
        XCTAssertEqual(status, 404)
        XCTAssertEqual(body, Data())
    }

    func testAHugeOneIsCutOff() async throws {
        node.answers { try await $0.answer(200, [:], String(repeating: "a", count: 100_000)) }
        let (_, body) = try await file().read(URL(string: "bzz://app.eth/swarm-manifest.json")!)
        XCTAssertEqual(body.count, 8193)
    }

    func testWhatCannotBeRead() async throws {
        node.answers { exchange in
            try await exchange.begin(200, ["Content-Type": "application/json"], length: 1000)
            try await exchange.write(Data(#"{"name""#.utf8))
        }
        for address in [
            "bzz://app.eth/swarm-manifest.json", "bzz://none.eth/swarm-manifest.json",
            "bzz://elsewhere.eth/swarm-manifest.json", "https://app.eth/swarm-manifest.json",
        ] {
            do {
                _ = try await file().read(URL(string: address)!)
                XCTFail(address)
            } catch {}
        }
        XCTAssertEqual(node.seen.count, 1)
    }
}
