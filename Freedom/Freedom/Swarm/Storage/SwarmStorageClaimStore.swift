import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "com.browser.Freedom", category: "SwarmStorage")

/// Which origin added which postage batch (SWIP storage extension
/// §"Permission Model"). A claim outlives the origin's storage grant and
/// its connection: the batch stays the user's, stays with the node, and
/// no other origin may add it (or move it to its relay) while the first
/// is away. Desktop keeps the same facts in `swarm-permissions.json`
/// plus `swarm-storage-claims.json`; one file does here, since nothing
/// about a claim depends on the connection row.
///
/// Fails closed: a file that exists but can't be read or parsed leaves
/// the store `unreadable`, every batch reads as claimed by someone else,
/// and nothing is written over the file.
@MainActor
@Observable
final class SwarmStorageClaimStore {
    struct Claim: Codable, Equatable {
        let origin: String
        var relay: String?
        let addedAt: Date
    }

    private struct File: Codable {
        var version = 1
        var claims: [String: Claim]
    }

    /// Keyed by the normalised batch ID (64 lower-case hex characters).
    private(set) var claims: [String: Claim] = [:]
    private(set) var unreadable = false
    @ObservationIgnored private let fileURL: URL

    nonisolated static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("swarm-storage-claims.json")
    }

    init(fileURL: URL = SwarmStorageClaimStore.defaultURL) {
        self.fileURL = fileURL
        load()
    }

    /// The origin that added `batchId`, or a sentinel that matches no
    /// origin while the file is unreadable.
    func claimant(of batchId: String) -> String? {
        if unreadable { return Self.unknownClaimant }
        return claims[batchId]?.origin
    }

    /// No origin string can equal this (permission keys never contain
    /// a space), so an unreadable store refuses every add.
    static let unknownClaimant = "unreadable claims"

    /// The batches `origin` added, oldest first.
    func batches(of origin: String) -> [(batchId: String, claim: Claim)] {
        claims.filter { $0.value.origin == origin }
            .map { (batchId: $0.key, claim: $0.value) }
            .sorted { $0.claim.addedAt == $1.claim.addedAt ? $0.batchId < $1.batchId : $0.claim.addedAt < $1.claim.addedAt }
    }

    func count(of origin: String) -> Int {
        claims.values.filter { $0.origin == origin }.count
    }

    /// Records (or, for the claiming origin, updates the relay of) a
    /// claim. Refuses a batch another origin holds. Returns whether the
    /// claim is now `origin`'s.
    @discardableResult
    func record(batchId: String, origin: String, relay: String?, now: Date = .now) -> Bool {
        guard !unreadable else { return false }
        if let existing = claims[batchId] {
            guard existing.origin == origin else { return false }
            claims[batchId]?.relay = relay
        } else {
            claims[batchId] = Claim(origin: origin, relay: relay, addedAt: now)
        }
        save()
        return true
    }

    /// Drops a claim this origin just recorded, when the node refused
    /// the batch outright (so it was never added).
    func remove(batchId: String, origin: String) {
        guard !unreadable, claims[batchId]?.origin == origin else { return }
        claims[batchId] = nil
        save()
    }

    /// The site a batch was added by, for the node's storage screens.
    func fundedBy(batchId: String) -> String? {
        unreadable ? nil : claims[batchId.lowercased().replacingOccurrences(of: "0x", with: "")]?.origin
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            claims = try decoder.decode(File.self, from: data).claims
        } catch {
            log.error("storage claims at \(self.fileURL.path, privacy: .public) unreadable, refusing all adds: \(error)")
            unreadable = true
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try encoder.encode(File(claims: claims)).write(to: fileURL, options: [.atomic])
        } catch {
            log.error("couldn't save storage claims: \(error)")
        }
    }
}
