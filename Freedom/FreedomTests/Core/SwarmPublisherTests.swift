@testable import Freedom
import XCTest

/// The user's own uploads, over the real engine and a scripted node.
@MainActor
final class SwarmPublisherTests: XCTestCase {
    private var phone: ScriptedPhone!
    private var publisher: SwarmPublisher { phone.publisher }
    private var folder: URL!
    /// The bodies the node was given, by what it was asked for.
    private let taken = Shared<[(target: String, headers: [String: String], body: Data)]>([])
    /// How many of an upload's four chunks the node has passed on.
    private let passedOn = Shared(4)

    override func setUp() async throws {
        phone = try await ScriptedPhone()
        folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "Site-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        phone.gateway.answers { [taken, passedOn] exchange in
            guard exchange.method == "POST" else {
                guard exchange.path == "/tags/7" else { return try await ScriptedSwarm.node(exchange) }
                return try await exchange.answer(200, ["Content-Type": "application/json"], """
                {"uid":7,"startedAt":"2026-01-01T00:00:00Z","split":4,"seen":0,"stored":4,"sent":\(passedOn.now),"synced":0,"address":""}
                """)
            }
            let body = try await exchange.body()
            taken.now.append((exchange.target, exchange.headers, body))
            try await exchange.answer(
                201, ["Content-Type": "application/json", "Swarm-Tag": "7"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#
            )
        }
    }

    override func tearDown() async throws {
        await phone.end()
        phone = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func write(_ path: String, _ data: Data) throws {
        let file = folder.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    private func publish(_ source: SwarmPublisher.Source) async throws -> SwarmPublisher.State {
        publisher.start(source)
        for _ in 0..<1000 {
            guard case .uploading = publisher.state else { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await publisher.refresh()
        return publisher.state
    }

    func testWhoPaidForABatch() async throws {
        let payer = try await publisher.payer(ofBatch: "0x" + ScriptedSwarm.batch.uppercased())
        XCTAssertNil(payer, "the user")
        do {
            _ = try await publisher.payer(ofBatch: String(repeating: "0", count: 64))
            XCTFail("there is no such batch")
        } catch {}
    }

    func testTextAndAFile() async throws {
        var state = try await publish(.text("Grüezi"))
        XCTAssertEqual(state, .done(reference: ScriptedSwarm.reference, name: "Text"))
        XCTAssertEqual(taken.now[0].target, "/bzz?name=text.txt")
        XCTAssertEqual(taken.now[0].headers["content-type"], "text/plain; charset=utf-8")
        XCTAssertEqual(taken.now[0].headers["swarm-postage-batch-id"], ScriptedSwarm.batch)
        XCTAssertEqual(taken.now[0].headers["swarm-pin"], "true")
        XCTAssertEqual(taken.now[0].body, Data("Grüezi".utf8))

        let photo = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try write("My photo.png", photo)
        state = try await publish(.file(folder.appending(path: "My photo.png")))
        XCTAssertEqual(state, .done(reference: ScriptedSwarm.reference, name: "My photo.png"))
        XCTAssertEqual(taken.now[1].target, "/bzz?name=My%20photo.png")
        XCTAssertEqual(taken.now[1].headers["content-type"], "image/png")
        XCTAssertEqual(taken.now[1].body, photo)

        // Both are in the list, the latest first.
        XCTAssertEqual(publisher.history.map(\.name), ["My photo.png", "Text"])
        XCTAssertEqual(publisher.history.map(\.kind), [.file, .data])
        let last = try XCTUnwrap(publisher.history.first)
        XCTAssertEqual(last.status, .completed)
        XCTAssertEqual(last.reference, ScriptedSwarm.reference)
        XCTAssertEqual(last.origin, SwarmPublisher.origin)
        XCTAssertEqual(last.bytesSize, photo.count)
        XCTAssertEqual(last.batchIdUsed, ScriptedSwarm.batch)
        XCTAssertEqual(last.tagUid, 7)
        XCTAssertLessThan(abs(try XCTUnwrap(last.started).timeIntervalSinceNow), 60)
        XCTAssertNotNil(last.ended)

        try await publisher.forget(last)
        XCTAssertEqual(publisher.history.map(\.name), ["Text"])
        try await publisher.forgetAll()
        XCTAssertEqual(publisher.history, [])
    }

    func testAFolder() async throws {
        let script = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try write("index.html", Data("<h1>hi</h1>".utf8))
        try write("assets/Zürich & more/app.js", script)
        try write(".DS_Store", Data("junk".utf8))
        // Longer than an archive has room for beside a file.
        let long = String(repeating: "d", count: 120) + ".txt"
        try write("assets/" + long, Data())

        let state = try await publish(.folder(folder))
        XCTAssertEqual(state, .done(reference: ScriptedSwarm.reference, name: folder.lastPathComponent))
        let sent = try XCTUnwrap(taken.now.first)
        XCTAssertEqual(sent.target, "/bzz")
        XCTAssertEqual(sent.headers["content-type"], "application/x-tar")
        XCTAssertEqual(sent.headers["swarm-collection"], "true")
        XCTAssertEqual(sent.headers["swarm-index-document"], "index.html")
        XCTAssertEqual(sent.body.count % 512, 0)
        for text in ["index.html", "<h1>hi</h1>", "app.js", long] {
            XCTAssertNotNil(sent.body.range(of: Data(text.utf8)), text)
        }
        XCTAssertNotNil(sent.body.range(of: script))
        XCTAssertNil(sent.body.range(of: Data("junk".utf8)))
        XCTAssertEqual(publisher.history.map(\.kind), [.directory])
        XCTAssertEqual(publisher.history.first?.bytesSize, script.count + 11)
    }

    func testWhatCannotBePublished() async throws {
        var state = try await publish(.folder(folder))
        XCTAssertEqual(state, .failed("The folder contains no files."))
        state = try await publish(.file(folder.appending(path: "gone.txt")))
        XCTAssertEqual(state, .failed("Could not read “gone.txt”."))
        // Nothing of either was sent, or written down.
        XCTAssertEqual(phone.gateway.seen, [])
        XCTAssertEqual(publisher.history, [])

        // One there is, but not for the app.
        try write("secret.txt", Data(count: 200_000))
        let secret = folder.appending(path: "secret.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: secret.path)
        state = try await publish(.file(secret))
        XCTAssertEqual(state, .failed(#"Could not read "secret.txt" (EIO)"#))
        XCTAssertEqual(publisher.history.map(\.status), [.failed])
        XCTAssertEqual(publisher.history.first?.errorMessage, #"Could not read "secret.txt" (EIO)"#)
        XCTAssertEqual(taken.now.count, 0)

        // And without storage.
        phone.gateway.answers { exchange in
            guard exchange.path == "/stamps" else { return try await ScriptedSwarm.node(exchange) }
            try await exchange.answer(200, ["Content-Type": "application/json"], #"{"stamps":[]}"#)
        }
        state = try await publish(.text("x"))
        guard case .failed(let words) = state else { return XCTFail("\(state)") }
        XCTAssertFalse(words.isEmpty)
        XCTAssertEqual(words, "No usable postage batch is available. Check your stamps before publishing.")
    }

    /// The rest isn't published as if it were all.
    func testAFolderThatCannotBeReadWhole() async throws {
        try write("index.html", Data("<h1>hi</h1>".utf8))
        try write("assets/main.txt", Data("main".utf8))
        let assets = folder.appending(path: "assets").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: assets)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: assets) }
        let state = try await publish(.folder(folder))
        XCTAssertEqual(state, .failed("Could not read “assets”."))
        XCTAssertEqual(taken.now.count, 0)
        XCTAssertEqual(publisher.history, [])
    }

    /// Something still writes to it: what was read is no whole file.
    func testAFileThatGrows() async throws {
        try write("log.txt", Data("abc".utf8))
        let log = folder.appending(path: "log.txt")
        phone.gateway.answers { [taken] exchange in
            if exchange.path == "/stamps" { try Data("abcdef".utf8).write(to: log) }
            guard exchange.method == "POST" else { return try await ScriptedSwarm.node(exchange) }
            taken.now.append((exchange.target, exchange.headers, try await exchange.body()))
            try await exchange.answer(201, ["Content-Type": "application/json"], #"{"reference":"\#(ScriptedSwarm.reference)"}"#)
        }
        let state = try await publish(.file(log))
        XCTAssertEqual(state, .failed(#"Could not read "log.txt" (EIO)"#))
        XCTAssertEqual(publisher.history.map(\.status), [.failed])
    }

    /// The node has it and passes it on: that is shown, and can be left.
    func testHowFarItIs() async throws {
        passedOn.now = 1
        publisher.start(.text("slow"))
        for _ in 0..<500 where publisher.state != .uploading(.text("slow"), percent: 25) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(publisher.state, .uploading(.text("slow"), percent: 25))
        await publisher.refresh()
        XCTAssertEqual(publisher.history.map(\.status), [.completed])
        publisher.reset()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(publisher.state, .idle)
    }
}
