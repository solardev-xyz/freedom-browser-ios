import CoreKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Something that was uploaded, by a page or by the user, as the engine's
/// list of them has it.
nonisolated struct SwarmPublished: Decodable, Equatable, Identifiable, Sendable {
    enum Kind: String {
        case data, file, directory, files, chunk, soc
        case feedCreate = "feed-create", feedUpdate = "feed-update", feedEntry = "feed-entry"
    }

    enum Status: String, Decodable { case uploading, completed, failed }

    let id: Int
    let name: String?
    let status: Status
    let reference: String?
    /// The site it came from, or `SwarmPublisher.origin`.
    let origin: String?
    let bytesSize: Int?
    let batchIdUsed: String?
    let tagUid: Int?
    let errorMessage: String?
    private let type: String
    private let timestamp: String
    private let completedAt: String?

    var kind: Kind { Kind(rawValue: type) ?? .data }
    var started: Date? { Self.date(timestamp) }
    var ended: Date? { completedAt.flatMap(Self.date) }

    private static func date(_ text: String) -> Date? {
        try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

/// Uploads what the user picks, and shows what was ever uploaded. The engine
/// makes both the upload and the list (freedom-core's design 0015,
/// `swarm.publish` and `swarm.history`).
@MainActor
@Observable
final class SwarmPublisher {
    /// Where the user's own uploads come from, as desktop names it.
    static let origin = "freedom://publish"

    enum Source: Equatable, Sendable {
        case text(String)
        case file(URL)
        case folder(URL)
    }

    enum State: Equatable {
        case idle
        /// `percent` is of what the node has passed on, once it has it all.
        case uploading(Source, percent: Int?)
        case done(reference: String, name: String)
        case failed(String)
    }

    private(set) var state = State.idle
    /// The latest first.
    private(set) var history: [SwarmPublished] = []

    @ObservationIgnored private let stores: SwarmStores
    @ObservationIgnored private let parents: SwarmParents
    @ObservationIgnored private var task: Task<Void, Never>?

    init(stores: SwarmStores, parents: SwarmParents) { (self.stores, self.parents) = (stores, parents) }

    // MARK: - Uploading

    func start(_ source: Source) {
        reset()
        state = .uploading(source, percent: nil)
        task = Task {
            do {
                try await publish(source)
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed((error as? CoreError)?.message ?? error.localizedDescription)
            }
            await refresh()
        }
    }

    /// An upload that is under way is given up.
    func reset() {
        task?.cancel()
        state = .idle
    }

    private func publish(_ source: Source) async throws {
        let isOpen = source.url?.startAccessingSecurityScopedResource() == true
        defer { if isOpen { source.url?.stopAccessingSecurityScopedResource() } }

        let upload = try await SwarmOwnUpload.of(source)
        let made: Made = try await ask("swarm.publish", upload.params, upload.parts, deadline: .progress)
        if let tag = made.tag_uid { try await follow(tag) }
        try Task.checkCancellation()
        state = .done(reference: made.reference, name: upload.name)
    }

    /// Until the node has passed all of it on. Its address is known by then,
    /// so what goes wrong here is no failure, and nobody waits for long.
    private func follow(_ tag: Int) async throws {
        let end = ContinuousClock.now + .seconds(600)
        while case .uploading(let source, _) = state, ContinuousClock.now < end {
            guard let sent: Sent = try? await ask("swarm.upload_status", ["tag_uid": .number(Double(tag))]) else { return }
            try Task.checkCancellation()
            state = .uploading(source, percent: Int(sent.progress))
            if sent.split > 0, sent.sent >= sent.split { return }
            try await Task.sleep(for: .seconds(2))
        }
    }

    private func ask<Answer: Decodable>(
        _ method: String, _ params: JSONValue, _ parts: [SwarmParent.Part] = [],
        deadline: CoreDeadline = .session(300_000)
    ) async throws -> Answer {
        let session = try await stores.runtime.run().session
        let answered: SwarmStores.Answered = try await parents.with(.init(session: session, parts: parts)) { begun in
            try await session.request(method, params, as: .shell, deadline: deadline, begun: begun)
        }
        return try answered.value()
    }

    private struct Made: Decodable { let reference: String; let tag_uid: Int? }
    private struct Sent: Decodable { let split, sent, progress: Double }

    /// The site that paid for a batch of storage, or nil if it was the user.
    func payer(ofBatch id: String) async throws -> String? {
        let batch: Batch = try await ask("swarm.stamps", ["id": .string(Hex.stripped(id).lowercased())])
        return batch.fundedBy
    }

    private struct Batch: Decodable { let fundedBy: String? }

    // MARK: - What was uploaded

    /// Keeps the list as it is while someone looks at it.
    func watch() async {
        while !Task.isCancelled {
            await refresh()
            let isUploading = history.contains { $0.status == .uploading }
            try? await Task.sleep(for: .seconds(isUploading ? 2 : 10))
        }
    }

    func refresh() async {
        guard let now: [SwarmPublished] = try? await stores.ask("history", "list"), now != history else { return }
        history = now
    }

    /// What was uploaded stays on Swarm; only the list forgets it.
    func forget(_ published: SwarmPublished) async throws {
        let _: Ignored = try await stores.ask("history", "remove", ["id": .init(published.id)])
        await refresh()
    }

    func forgetAll() async throws {
        let _: Ignored = try await stores.ask("history", "clear")
        await refresh()
    }
}

/// An upload of the user's, as the engine takes it.
nonisolated struct SwarmOwnUpload: Sendable {
    let name: String
    let params: JSONValue
    let parts: [SwarmParent.Part]

    /// Looks at the files, but reads none of them: the engine asks for them
    /// one after the other.
    @concurrent
    static func of(_ source: SwarmPublisher.Source) async throws -> SwarmOwnUpload {
        switch source {
        case .text(let text):
            let data = Data(text.utf8)
            return .init(
                kind: "data", name: "Text",
                ["name": "text.txt", "content_type": "text/plain; charset=utf-8", "parts": [entry(0, data.count)]],
                [.data(data)]
            )
        case .file(let file):
            let name = file.lastPathComponent
            guard let length = length(of: file) else { throw Refused.unreadable(name) }
            let type = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
            return .init(
                kind: "file", name: name,
                [
                    "name": .string(name), "content_type": .string(type ?? "application/octet-stream"),
                    "parts": [entry(0, length)],
                ],
                [.file(file, length: length)]
            )
        case .folder(let folder):
            let files = try files(in: folder)
            guard !files.isEmpty else { throw Refused.empty }
            // Its files are named in a part of their own, as there may be
            // many.
            var list = Data()
            let encoder = JSONEncoder()
            for (number, file) in files.enumerated() {
                list += try encoder.encode(entry(number + 1, file.length, path: file.path)) + [0x0A]
            }
            return .init(
                kind: "collection", history: "directory", name: folder.lastPathComponent,
                ["list": entry(0, list.count)],
                [.data(list)] + files.map { .file($0.url, length: $0.length) }
            )
        }
    }

    private init(
        kind: String, history: String? = nil, name: String, _ params: [String: JSONValue], _ parts: [SwarmParent.Part]
    ) {
        (self.name, self.parts) = (name, parts)
        self.params = .object(params.merging([
            "kind": .string(kind), "pin": true, "deferred": true,
            "history": ["type": .string(history ?? kind), "name": .string(name)],
        ]) { $1 })
    }

    enum Refused: LocalizedError, Equatable {
        case empty
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .empty: "The folder contains no files."
            case .unreadable(let name): "Could not read “\(name)”."
            }
        }
    }

    private static func entry(_ part: Int, _ length: Int, path: String? = nil) -> JSONValue {
        var entry: [String: JSONValue] = ["part": .number(Double(part)), "bytes": .number(Double(length))]
        if let path { entry["path"] = .string(path) }
        return .object(entry)
    }

    private static func length(of file: URL) -> Int? {
        let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true ? values?.fileSize : nil
    }

    /// All there are, however deep, by their paths. Nobody means to publish
    /// what Finder leaves behind.
    /// One that can't be read is no reason to publish the rest without it.
    private static func files(in folder: URL) throws -> [(url: URL, path: String, length: Int)] {
        var unreadable: URL?
        guard let all = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: .producesRelativePathURLs,
            errorHandler: { file, _ in
                unreadable = file
                return false
            }
        ) else { throw Refused.unreadable(folder.lastPathComponent) }
        var found: [(url: URL, path: String, length: Int)] = []
        while let file = all.nextObject() as? URL {
            guard file.lastPathComponent != ".DS_Store" else { continue }
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
                throw Refused.unreadable(file.lastPathComponent)
            }
            guard values.isRegularFile == true else { continue }
            guard let length = values.fileSize else { throw Refused.unreadable(file.lastPathComponent) }
            found.append((file, file.relativePath, length))
        }
        if let unreadable { throw Refused.unreadable(unreadable.lastPathComponent) }
        return found.sorted { $0.path < $1.path }
    }
}

extension SwarmPublisher.Source {
    /// What the user has picked, which the app may read as long as it says
    /// so.
    var url: URL? {
        switch self {
        case .text: nil
        case .file(let url), .folder(let url): url
        }
    }
}
