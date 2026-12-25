import Foundation

/// The names of things on Radicle.
nonisolated enum RadicleID {
    /// A repository's, as `rad:z…`, or nil for what is none.
    static func repository(_ text: String?) -> String? {
        guard var text else { return nil }
        for prefix in ["rad://", "rad:"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
            break
        }
        return text.wholeMatch(of: /z[1-9A-HJ-NP-Za-km-z]{20,60}/) == nil ? nil : "rad:" + text
    }

    /// Whether it is an issue's, a patch's, a revision's or a comment's,
    /// whole or its first digits.
    static func isObject(_ text: String) -> Bool { text.wholeMatch(of: /[0-9a-f]{6,40}/) != nil }
}

/// What a site wants to publish as the user: read from what the page sent,
/// shown to the user, and signed as it was shown.
nonisolated struct RadicleWrite: Equatable, Sendable {
    /// What the user says to it.
    enum Outcome: String {
        /// This once. A rule that would have written by itself is taken back.
        case once
        /// And from now on without asking, as often as the engine lets it.
        case always
        /// Not this, and the site has to ask again each time.
        case stop
    }

    enum State: String, Sendable { case open, closed, solved }

    enum Change: Equatable, Sendable {
        case issue(title: String, description: String, labels: [String])
        case comment(issue: String, body: String, replyTo: String?)
        case state(issue: String, State)
        /// `revision` is the patch itself where the page names none: its
        /// first one has the same name.
        case patchComment(patch: String, revision: String?, body: String)
    }

    /// `rad:z…`
    let repository: String
    let change: Change

    /// Nil for a method that writes nothing. The limits, and the words for
    /// what is beyond them, are the desktop's.
    init?(_ method: String, _ params: JSONValue) throws(PageRefusal) {
        let params = Params(json: params)
        switch method {
        case "radicle_createIssue":
            repository = try params.repository()
            change = .issue(
                title: try params.text("title", "invalid_title", upTo: 200),
                description: try params.text("description", "invalid_body", upTo: 65536), labels: try params.labels()
            )
        case "radicle_commentIssue":
            repository = try params.repository()
            change = .comment(
                issue: try params.object("issueId"), body: try params.text("body", "invalid_body", upTo: 65536),
                replyTo: params.has("replyTo") ? try params.object("replyTo") : nil
            )
        case "radicle_editIssueState":
            repository = try params.repository()
            let issue = try params.object("issueId")
            guard let state = params.json["state"]?.string.flatMap(State.init) else {
                throw PageRefusal(-32602, "state must be 'open', 'closed' or 'solved'", reason: "invalid_state")
            }
            change = .state(issue: issue, state)
        case "radicle_commentPatch":
            repository = try params.repository()
            change = .patchComment(
                patch: try params.object("patchId"),
                revision: params.has("revisionId") ? try params.object("revisionId") : nil,
                body: try params.text("body", "invalid_body", upTo: 65536)
            )
        default: return nil
        }
    }

    /// What a site has written, whole, with what it is.
    struct Fact: Equatable {
        let label, text: String
        var isCode = false

        init(_ label: String, _ text: String, isCode: Bool = false) {
            (self.label, self.text, self.isCode) = (label, text, isCode)
        }
    }

    /// All of it, as the user is shown it.
    var shown: [Fact] {
        [Fact("Repository", repository, isCode: true)] + {
            switch change {
            case .issue(let title, let description, let labels):
                [Fact("Title", title), Fact("Description", description)] + labels.map { Fact("Label", $0) }
            case .comment(let issue, let body, let replyTo):
                [Fact("Issue", issue, isCode: true), Fact("Comment", body)]
                    + (replyTo.map { [Fact("In reply to comment", $0, isCode: true)] } ?? [])
            case .state(let issue, let state):
                [Fact("Issue", issue, isCode: true), Fact("New state", state.rawValue)]
            case .patchComment(let patch, let revision, let body):
                [Fact("Patch", patch, isCode: true)]
                    // Nobody has checked that they belong together.
                    + (revision.map { [Fact("Revision (of this patch, the site says)", $0, isCode: true)] } ?? [])
                    + [Fact("Comment", body)]
            }
        }()
    }

    private struct Params {
        let json: JSONValue

        func has(_ name: String) -> Bool { json[name] != nil && json[name] != .null }

        func repository() throws(PageRefusal) -> String {
            guard let id = RadicleID.repository(json["rid"]?.string) else { throw .noRepository }
            return id
        }

        func object(_ name: String) throws(PageRefusal) -> String {
            guard let id = json[name]?.string, RadicleID.isObject(id) else {
                throw PageRefusal(-32602, "Invalid collaborative object id", reason: "invalid_id")
            }
            return id
        }

        func text(_ name: String, _ reason: String, upTo most: Int) throws(PageRefusal) -> String {
            guard let text = json[name]?.string, !Self.isBlank(text) else {
                throw PageRefusal(-32602, "\(name) must be a non-empty string", reason: reason)
            }
            guard text.utf8.count <= most else {
                throw PageRefusal(-32602, "\(name) exceeds \(most) bytes", reason: "payload_too_large")
            }
            return text
        }

        func labels() throws(PageRefusal) -> [String] {
            guard has("labels") else { return [] }
            guard case .array(let items)? = json["labels"], items.count <= 10 else { throw Self.noLabels }
            let labels = items.compactMap(\.string)
            guard labels.count == items.count, labels.allSatisfy({ !Self.isBlank($0) && $0.utf8.count <= 100 }) else {
                throw Self.noLabels
            }
            return labels
        }

        private static func isBlank(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }
        private static let noLabels = PageRefusal(
            -32602, "labels must be an array of short strings (max 10)", reason: "invalid_labels"
        )
    }
}

nonisolated extension PageRefusal {
    static let noRepository = PageRefusal(-32602, "Invalid Radicle repository ID", reason: "invalid_rid")
}
