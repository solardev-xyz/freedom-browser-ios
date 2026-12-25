import CoreKit
@testable import Freedom
import XCTest

/// `window.radicle` with the engine's permissions and a scripted node.
@MainActor
final class RadiclePagesTests: XCTestCase {
    private var phone: ScriptedPhone!
    private var node: ScriptedRadicle { phone.repositories }
    private let site = "https://forge.example"
    private let repository = ScriptedRadicle.repository
    private lazy var tab = Tab("https://forge.example/x", 1)

    override func setUp() async throws { phone = try await ScriptedPhone() }

    override func tearDown() async throws {
        await phone.end()
        phone = nil
    }

    // MARK: - Asking

    private enum Answer: Equatable {
        case result(JSONValue)
        case error(Int, String, reason: String?)
    }

    private func ask(_ method: String, _ params: JSONValue = [:], from tab: Tab? = nil) async -> Answer {
        switch await phone.radicle.request("radicle_" + method, params, from: tab ?? self.tab) {
        case .result(let result): .result(result)
        case .error(let refusal): .error(refusal.code, refusal.message, reason: refusal.data?["reason"]?.string)
        }
    }

    private func result(
        _ method: String, _ params: JSONValue = [:], from tab: Tab? = nil, line: UInt = #line
    ) async throws -> JSONValue {
        let answer = await ask(method, params, from: tab)
        guard case .result(let result) = answer else { XCTFail("\(method): \(answer)", line: line); return .null }
        return result
    }

    private func eventually(_ note: String, line: UInt = #line, _ isSo: () -> Bool) async throws {
        for _ in 0..<200 where !isSo() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isSo(), note, line: line)
    }

    private let yes: (RadicleQuestion?) -> CorePrompt.Decision = { _ in .approved([:]) }
    private let no: (RadicleQuestion?) -> CorePrompt.Decision = { _ in .rejected }

    /// To a write: once, always, or stop.
    private func say(_ outcome: RadicleWrite.Outcome) -> (RadicleQuestion?) -> CorePrompt.Decision {
        { _ in .approved(["outcome": .string(outcome.rawValue)]) }
    }

    private func connect(_ tab: Tab? = nil) async throws {
        let tab = tab ?? self.tab
        tab.answersRadicle(yes)
        _ = try await result("requestAccess", from: tab)
        tab.answersNothing()
        try await eventually("it is told") { !tab.heard.isEmpty }
        tab.heard = []
    }

    private func grant() async throws -> RadicleSite? { try await phone.radicleSites.site(site) }

    // MARK: - Connecting

    func testASiteIsConnectedAndDisconnected() async throws {
        var able = try await result("getCapabilities")
        XCTAssertEqual(able["reason"], "not-connected")
        XCTAssertEqual(able["writes"], ["issue", "issueComment", "issueState", "patchComment"])
        var answer = await ask("getNodeStatus")
        XCTAssertEqual(answer, .error(4100, "Origin not authorized. Call radicle_requestAccess first.", reason: nil))
        tab.answersRadicle(no)
        answer = await ask("requestAccess")
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        var known = try await grant()
        XCTAssertNil(known)

        tab.answersRadicle({ question in
            XCTAssertEqual(question, .connect)
            return .approved([:])
        })
        let connected = try await result("requestAccess")
        XCTAssertEqual(connected["origin"], .string(site))
        XCTAssertEqual(connected["capabilities"]?["canUseNode"], true)
        try await eventually("it is told") { self.tab.heard == [.radicle("connect", ["origin": .string(self.site)])] }
        // Nobody is asked twice.
        tab.answersNothing()
        _ = try await result("requestAccess")
        XCTAssertEqual(tab.heard.count, 1)
        able = try await result("getCapabilities")
        XCTAssertEqual(able["reason"], .null)

        let status = try await result("getNodeStatus")
        XCTAssertEqual(status, ["running": true, "status": "running", "peers": 3, "alias": "phone"])
        try await eventually("the app knows it") { self.phone.radicleSites.all.map(\.origin) == [self.site] }

        let gone = try await result("disconnect")
        XCTAssertEqual(gone, ["connected": false])
        XCTAssertEqual(tab.heard.last, .radicle("disconnect", ["origin": .string(site)]))
        known = try await grant()
        XCTAssertNil(known)
    }

    func testAPageHasToHaveAnAddress() async throws {
        let sandbox = Tab("about:blank", 5)
        let answer = await ask("getCapabilities", from: sandbox)
        XCTAssertEqual(answer, .error(4100, "This page has no address to connect from yet", reason: "no_address"))
    }

    func testANodeThatIsOffSaysSo() async throws {
        try await connect()
        (node.whyNot, node.status) = ("node-stopped", .stopped)
        let able = try await result("getCapabilities")
        XCTAssertEqual(able["reason"], "node-stopped")
        let status = try await result("getNodeStatus")
        XCTAssertEqual(status, ["running": false, "status": "stopped"])
        var answer = await ask("listSeededRepos")
        XCTAssertEqual(answer, .error(4900, "Radicle node is not running", reason: "node-stopped"))
        answer = await ask("seed", ["rid": .string(repository)])
        XCTAssertEqual(answer, .error(4900, "Radicle node is not running", reason: "node-stopped"))
        // Switched off altogether, a page learns nothing else.
        node.whyNot = "integration-disabled"
        answer = await ask("getCapabilities")
        XCTAssertEqual(answer, .error(4900, "Radicle integration is disabled", reason: "integration-disabled"))
        XCTAssertEqual(node.asked, [])
    }

    // MARK: - Repositories

    func testTheUserIsAskedAboutEachRepository() async throws {
        try await connect()
        var answer = await ask("seed", ["rid": "z0000000000000000000000000"])
        XCTAssertEqual(answer, .error(-32602, "Invalid Radicle repository ID", reason: "invalid_rid"))
        node.whyNoRoom = "It is full"
        answer = await ask("seed", ["rid": .string(repository)])
        XCTAssertEqual(answer, .error(4900, "It is full", reason: "storage-full"))
        node.whyNoRoom = nil

        tab.answersRadicle(no)
        answer = await ask("seed", ["rid": .string(repository)])
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        XCTAssertEqual(node.asked, [])
        tab.answersRadicle({ [repository] question in
            XCTAssertEqual(question, .seed(repository))
            return .approved([:])
        })
        let bare = String(repository.dropFirst(4))
        let seeding = try await result("seed", ["rid": .string("rad://" + bare)])
        XCTAssertEqual(seeding["rid"], .string(repository))
        XCTAssertEqual(seeding["status"]?["state"], "fetching")
        XCTAssertEqual(node.asked, ["fetch \(repository)"])

        // It hears how it goes, but not where this phone keeps things.
        phone.radicle.fetching([
            "rid": repository, "state": "failed", "lastError": "can't open /var/mobile/x",
            "progress": ["phase": "failed", "reason": "timeout at /var/mobile"],
            "recentAttempts": [["nid": "z6Mk", "error": "the repository was not found in /var/mobile"]],
        ])
        XCTAssertEqual(tab.heard, [.radicle("seedStatus", [
            "rid": .string(repository), "state": "failed", "lastError": "the fetch failed",
            "progress": ["phase": "failed", "reason": "the fetch failed"],
            "recentAttempts": [["nid": "z6Mk", "error": "not found"]],
        ])])

        node.forget()
        tab.answersRadicle({ [repository] question in
            XCTAssertEqual(question, .unseed(repository))
            return .approved([:])
        })
        let stopped = try await result("unseed", ["rid": .string(repository)])
        XCTAssertEqual(stopped, ["rid": .string(repository), "seeded": false])
        XCTAssertEqual(node.asked, ["cancel \(repository)", "unseed \(repository)"])
    }

    /// Fetching a repository would seed it, so without a question it is only
    /// for those the user seeds.
    func testOnlyWhatIsSeededIsSynced() async throws {
        try await connect()
        _ = try await result("sync", ["rid": .string(repository)])
        XCTAssertEqual(node.asked, ["list", "fetch \(repository)"])
        node.forget()
        let answer = await ask("sync", ["rid": "rad:z4V1sjrXqjvFdnCUbxPFqd5p4DtH5"])
        XCTAssertEqual(answer, .error(-32602, "Repository is not seeded", reason: "not_seeded"))
        XCTAssertEqual(node.asked, ["list"])
        let status = try await result("getSeedStatus", ["rid": .string(repository)])
        XCTAssertEqual(status["lastError"], "the fetch failed")
    }

    /// Another site's fetches are its own.
    func testOnlyThoseWhoAskHearOfFetches() async throws {
        try await connect()
        let other = Tab("https://other.example", 9)
        try await connect(other)
        _ = try await result("getSeedStatus", ["rid": .string(repository)])
        phone.radicle.fetching(["rid": repository, "state": "fetched"])
        XCTAssertEqual(tab.heard.count, 1)
        XCTAssertEqual(other.heard, [])
        try await phone.radicleSites.disconnect(site)
        tab.heard = []
        phone.radicle.fetching(["rid": repository, "state": "fetched"])
        XCTAssertEqual(tab.heard, [])
    }

    // MARK: - As the user

    func testASiteAsksToKnowWhoTheUserIs() async throws {
        try await connect()
        tab.answersRadicle(no)
        let answer = await ask("getIdentity")
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        XCTAssertEqual(node.asked, [])
        tab.answersRadicle({ question in
            XCTAssertEqual(question, .identity)
            return .approved([:])
        })
        let who = try await result("getIdentity")
        XCTAssertEqual(who["did"], "did:key:z6Mk")
        tab.answersNothing()
        _ = try await result("getIdentity")
        let status = try await result("getNodeStatus")
        XCTAssertEqual(status["nid"], "z6Mk")
        let known = try await grant()
        XCTAssertEqual(known?.mayAskToWrite, true)
        XCTAssertEqual(known?.writesAlways, false)
    }

    func testEachWriteIsShownAsItIsMade() async throws {
        try await connect()
        let issue: JSONValue = [
            "rid": .string(repository), "title": "It breaks", "description": "When I do *this*", "labels": ["bug", "ios"],
        ]
        let shown = RadicleQuestion.write(
            try XCTUnwrap(RadicleWrite("radicle_createIssue", issue)), isRationed: false
        )
        // The first one asks who the user is as well.
        tab.answersRadicle(yes, { question in
            XCTAssertEqual(question, shown)
            return .rejected
        })
        let answer = await ask("createIssue", issue)
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        XCTAssertEqual(node.asked, [])

        tab.answersRadicle(say(.once), say(.once), say(.once), say(.once))
        let made = try await result("createIssue", issue)
        XCTAssertEqual(made, ["id": "a1b2c3"])
        _ = try await result("commentIssue", ["rid": .string(repository), "issueId": "a1b2c3", "body": "Me too"])
        _ = try await result("editIssueState", ["rid": .string(repository), "issueId": "a1b2c3", "state": "solved"])
        // A patch's first revision has the patch's name.
        _ = try await result("commentPatch", ["rid": .string(repository), "patchId": "abcdef", "body": "Nice"])
        XCTAssertEqual(node.asked, [
            "issue \(repository) It breaks|When I do *this*|bug,ios", "comment \(repository) a1b2c3|Me too|-",
            "state \(repository) a1b2c3|solved", "patch \(repository) abcdef|Nice",
        ])
    }

    /// What each question says, line by line.
    func testWhatAQuestionShows() throws {
        func shown(_ method: String, _ params: JSONValue) throws -> [String] {
            var params = params
            if case .object(var members) = params {
                members["rid"] = .string(repository)
                params = .object(members)
            }
            return try XCTUnwrap(RadicleWrite("radicle_" + method, params)).shown.map {
                "\($0.label): \($0.text)\($0.isCode ? " (code)" : "")"
            }
        }
        let first = "Repository: \(repository) (code)"
        XCTAssertEqual(
            try shown("createIssue", ["title": "It breaks", "description": "When I do *this*", "labels": ["bug", "ios"]]),
            [first, "Title: It breaks", "Description: When I do *this*", "Label: bug", "Label: ios"]
        )
        XCTAssertEqual(
            try shown("commentIssue", ["issueId": "a1b2c3", "body": "Me too"]), [first, "Issue: a1b2c3 (code)", "Comment: Me too"]
        )
        XCTAssertEqual(
            try shown("commentIssue", ["issueId": "a1b2c3", "body": "Me too", "replyTo": "d4e5f6"]),
            [first, "Issue: a1b2c3 (code)", "Comment: Me too", "In reply to comment: d4e5f6 (code)"]
        )
        XCTAssertEqual(
            try shown("editIssueState", ["issueId": "a1b2c3", "state": "solved"]), [first, "Issue: a1b2c3 (code)", "New state: solved"]
        )
        XCTAssertEqual(
            try shown("commentPatch", ["patchId": "abcdef", "revisionId": "fedcba", "body": "Nice"]),
            [first, "Patch: abcdef (code)", "Revision (of this patch, the site says): fedcba (code)", "Comment: Nice"]
        )
        XCTAssertEqual(try shown("commentPatch", ["patchId": "abcdef", "body": "Nice"]), [first, "Patch: abcdef (code)", "Comment: Nice"])
    }

    /// Five at once, and then the user again.
    func testARuleWritesOnlySoOften() async throws {
        try await connect()
        let comment: JSONValue = ["rid": .string(repository), "issueId": "a1b2c3", "body": "Again"]
        tab.answersRadicle(yes, say(.always))
        _ = try await result("commentIssue", comment)
        var known = try await grant()
        XCTAssertEqual(known?.writesAlways, true)
        tab.answersNothing()
        for _ in 0..<5 { _ = try await result("commentIssue", comment) }
        XCTAssertEqual(node.asked.count, 6)

        let write = try XCTUnwrap(RadicleWrite("radicle_commentIssue", comment))
        tab.answersRadicle({ question in
            XCTAssertEqual(question, .write(write, isRationed: true))
            return .approved(["outcome": "stop"])
        })
        let answer = await ask("commentIssue", comment)
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        XCTAssertEqual(node.asked.count, 6)
        known = try await grant()
        XCTAssertEqual(known?.writesAlways, false)
        XCTAssertEqual(known?.mayAskToWrite, true)
        // From now on each one is asked about.
        tab.answersRadicle({ question in
            XCTAssertEqual(question, .write(write, isRationed: false))
            return .rejected
        })
        _ = await ask("commentIssue", comment)
    }

    /// What was agreed to is for the page that asked, while it is there and
    /// connected.
    func testAYesIsNotForAPageThatIsGone() async throws {
        try await connect()
        let comment: JSONValue = ["rid": .string(repository), "issueId": "a1b2c3", "body": "Late"]
        tab.answersRadicle(yes, { [tab] _ in
            tab.load("https://forge.example/y", 2)
            return .approved(["outcome": "once"])
        })
        var answer = await ask("commentIssue", comment)
        XCTAssertEqual(answer, .error(4001, "User rejected the request", reason: nil))
        // Disconnected in another tab while the question was open.
        var open: CorePrompt?
        tab.asked = { open = $0 }
        async let late = ask("commentIssue", comment)
        try await eventually("it is asked") { open != nil }
        try await phone.radicleSites.disconnect(site)
        open?.decide(.approved(["outcome": "always"]))
        answer = await late
        XCTAssertEqual(answer, .error(4100, "The origin is not authorized for this operation", reason: "not_connected"))
        XCTAssertEqual(node.asked, [])
    }

    func testAPageHearsOnlyWhatKindOfErrorItWas() async throws {
        try await connect()
        node.failure = "repository not found in /var/mobile/x"
        var answer = await ask("listSeededRepos")
        XCTAssertEqual(answer, .error(-32603, "not found", reason: "repo_not_found"))
        node.failure = "announce refs failed: /var/mobile/node.sock"
        tab.answersRadicle(yes, say(.once))
        answer = await ask("editIssueState", ["rid": .string(repository), "issueId": "a1b2c3", "state": "open"])
        XCTAssertEqual(answer, .error(-32603, "the write failed", reason: "announce_failed"))
        answer = await ask("sell")
        XCTAssertEqual(answer, .error(4200, "Unknown method: radicle_sell", reason: nil))
    }

    // MARK: - What a write may be

    func testWhatIsTooMuchOrMissingIsRefused() async throws {
        let id = JSONValue.string(repository)
        let body = JSONValue.string(String(repeating: "x", count: 65537))
        for (method, params, message, reason) in [
            ("createIssue", ["rid": "x"], "Invalid Radicle repository ID", "invalid_rid"),
            ("createIssue", ["rid": id], "title must be a non-empty string", "invalid_title"),
            ("createIssue", ["rid": id, "title": " \n"], "title must be a non-empty string", "invalid_title"),
            ("createIssue", ["rid": id, "title": .string(String(repeating: "ü", count: 101)), "description": "x"],
             "title exceeds 200 bytes", "payload_too_large"),
            ("createIssue", ["rid": id, "title": "x"], "description must be a non-empty string", "invalid_body"),
            ("createIssue", ["rid": id, "title": "x", "description": "x", "labels": ["a", 5]],
             "labels must be an array of short strings (max 10)", "invalid_labels"),
            ("createIssue", ["rid": id, "title": "x", "description": "x", "labels": "bug"],
             "labels must be an array of short strings (max 10)", "invalid_labels"),
            ("commentIssue", ["rid": id, "issueId": "ABCDEF", "body": "x"], "Invalid collaborative object id", "invalid_id"),
            ("commentIssue", ["rid": id, "issueId": "abcdef", "body": body], "body exceeds 65536 bytes", "payload_too_large"),
            ("commentIssue", ["rid": id, "issueId": "abcdef", "body": "x", "replyTo": 5],
             "Invalid collaborative object id", "invalid_id"),
            ("editIssueState", ["rid": id, "issueId": "abcdef", "state": "gone"],
             "state must be 'open', 'closed' or 'solved'", "invalid_state"),
            ("commentPatch", ["rid": id, "patchId": "abcdef", "revisionId": "", "body": "x"],
             "Invalid collaborative object id", "invalid_id"),
        ] as [(String, JSONValue, String, String)] {
            do {
                _ = try RadicleWrite("radicle_" + method, params)
                XCTFail("\(method) \(params)")
            } catch {
                XCTAssertEqual(error, PageRefusal(-32602, message, reason: reason))
            }
        }
        XCTAssertNil(try RadicleWrite("radicle_getIdentity", [:]))
    }
}
