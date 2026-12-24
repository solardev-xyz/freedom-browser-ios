@testable import Freedom
import Foundation
import XCTest

/// swarm-kit's own suites, which apps run against the desktop too, in a real
/// web view: this app's page scripts, its bridge, the engine and a wallet,
/// with a Swarm in memory. They come from a checkout next to this one, and
/// are skipped where there is none.
@MainActor
final class SwarmComplianceTests: XCTestCase {
    private static let kit = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("swarm-kit/examples")

    private struct Report: Decodable {
        struct Result: Decodable {
            let id, status, label: String
            let error: JSONValue?
        }

        let results: [Result]
    }

    private var phone: ScriptedPhone!

    override func setUp() async throws { phone = try await ScriptedPhone() }

    override func tearDown() async throws {
        await phone.end()
        phone = nil
    }

    private func report(_ bundle: String, _ run: String) async throws -> [Report.Result] {
        let file = ProcessInfo.processInfo.environment["SWARM_KIT"].map(URL.init(fileURLWithPath:)) ?? Self.kit
        guard let kit = try? Data(contentsOf: file.appendingPathComponent(bundle)) else {
            throw XCTSkip("no swarm-kit at \(file.path)")
        }
        let site = try await ScriptedSwarm()
        defer { site.stop() }
        site.answers { exchange in
            if exchange.path == "/swarm-kit.js" { return try await exchange.answer(200, ["Content-Type": "text/javascript"], kit) }
            try await exchange.answer(200, ["Content-Type": "text/html"], "<!DOCTYPE html><title>Compliance</title>")
        }
        let swarm = MemorySwarm()
        swarm.use(for: phone.gateway)
        swarm.arrived = { [world = phone.world] in world.sockets[$0]?.push($1) }

        let tab = WebTab(phone)
        tab.asked = { prompt in
            guard case .swarm(let question) = prompt.kind else { return XCTFail("\(prompt.kind)") }
            if case .feed(let view) = question {
                prompt.decide(.approved(["identity": .string(view.active), "alwaysAllow": true]))
            } else {
                prompt.decide(.approved(["alwaysAllow": true]))
            }
        }
        try await tab.load(site.address)
        let text = try await tab.run("const kit = await import('/swarm-kit.js'); return JSON.stringify(await kit.\(run))")
        return try JSONDecoder().decode(Report.self, from: Data(XCTUnwrap(text.string).utf8)).results
    }

    func testTheProviderSuite() async throws {
        let results = try await report("provider-compliance/swarm-kit.js", "runSwarmProviderCompliance(window.swarm)")
        XCTAssertEqual(results.filter { $0.status != "pass" }.map { "\($0)" }, [])
        XCTAssertGreaterThanOrEqual(results.count, 12)
    }

    /// Deliveries are immediate here, so a warning is a message that never
    /// came.
    func testTheTestCenter() async throws {
        let suites = ["bootstrap", "cac", "soc", "feed", "indexed-soc", "primitives", "stress", "messaging"]
        let results = try await report(
            "test-center/swarm-kit.js", "runSwarmProviderTestCenter(window.swarm, {suites: \(suites)})"
        )
        // Before its #4, swarm-kit wanted an error for a subscription that
        // is over.
        let failed = results.filter { $0.status != "pass" && !$0.label.hasSuffix("subscription_not_found") }
        XCTAssertEqual(failed.map { "\($0)" }, [])
        XCTAssertGreaterThanOrEqual(results.count, 38)
    }
}
