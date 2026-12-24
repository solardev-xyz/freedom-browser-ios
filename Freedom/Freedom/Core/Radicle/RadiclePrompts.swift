import SwiftUI

/// What a site wants of the user's Radicle node, in one sheet for each.
struct RadiclePrompt: View {
    let prompt: CorePrompt
    let question: RadicleQuestion

    var body: some View {
        switch question {
        case .connect: ConnectToRadicle(prompt: prompt)
        case .seed(let id): SeedPrompt(prompt: prompt, repository: id)
        case .unseed(let id): UnseedPrompt(prompt: prompt, repository: id)
        case .identity: IdentityPrompt(prompt: prompt)
        case .write(let write, let isRationed): WritePrompt(prompt: prompt, write: write, isRationed: isRationed)
        }
    }
}

private struct ConnectToRadicle: View {
    let prompt: CorePrompt

    var body: some View {
        PromptForm(prompt: prompt, title: "Connect to Radicle", caption: "This site wants to use your Radicle node") {
            PromptPoints("This will allow the site to:", [
                "See your node's status and the repositories you seed", "Ask to seed or sync repositories",
            ])
            PromptNote(
                "It can't write anything as you: for that it has to ask separately. You can disconnect it at any time.",
                systemImage: "info.circle"
            )
            PrimaryActionButton(title: "Connect", systemImage: "checkmark") { prompt.decide(.approved([:])) }
        }
    }
}

private struct SeedPrompt: View {
    let prompt: CorePrompt
    let repository: String

    var body: some View {
        PromptForm(prompt: prompt, title: "Seed repository", caption: "This site asks your node to seed a repository") {
            RadicleFact("Repository", repository, isCode: true)
            PromptPoints("This will:", [
                "Download the repository to this phone", "Share it with the Radicle network from your node",
            ])
            PromptNote("It uses storage and bandwidth until you stop seeding it.", systemImage: "externaldrive")
            PrimaryActionButton(title: "Seed repository", systemImage: "checkmark") { prompt.decide(.approved([:])) }
        }
    }
}

private struct UnseedPrompt: View {
    let prompt: CorePrompt
    let repository: String

    var body: some View {
        PromptForm(
            prompt: prompt, title: "Stop seeding", caption: "This site asks your node to stop seeding a repository"
        ) {
            RadicleFact("Repository", repository, isCode: true)
            PromptNote(
                "Your node stops sharing this repository until you seed it again. A download of it that is still running ends.",
                systemImage: "info.circle"
            )
            PrimaryActionButton(title: "Stop seeding", systemImage: "stop.circle") { prompt.decide(.approved([:])) }
        }
    }
}

private struct IdentityPrompt: View {
    let prompt: CorePrompt

    var body: some View {
        PromptForm(
            prompt: prompt, title: "Radicle identity", caption: "This site wants to act as your Radicle identity"
        ) {
            PromptPoints("This will allow the site to:", [
                "Know your Radicle identity (DID) and alias",
                "Ask to open issues, to comment, and to change issues as you. You approve each one.",
            ])
            PromptNote(
                "What it writes is signed by you and published to the Radicle network. It can't be taken back.",
                systemImage: "exclamationmark.triangle", isWarning: true
            )
            PrimaryActionButton(title: "Allow", systemImage: "checkmark") { prompt.decide(.approved([:])) }
        }
    }
}

// MARK: - A write

private struct WritePrompt: View {
    let prompt: CorePrompt
    let write: RadicleWrite
    let isRationed: Bool
    @State private var isAlways: Bool

    init(prompt: CorePrompt, write: RadicleWrite, isRationed: Bool) {
        (self.prompt, self.write, self.isRationed) = (prompt, write, isRationed)
        _isAlways = State(initialValue: isRationed)
    }

    var body: some View {
        PromptForm(prompt: prompt, title: words.title, caption: words.caption) {
            if isRationed {
                PromptNote(
                    "This site has written as often as it may without asking: 5 times in a row, then once every 30 seconds, and at most 50 times a day.",
                    systemImage: "hourglass"
                )
            }
            RadicleFact("Repository", write.repository, isCode: true)
            content
            PromptNote(
                "This is signed with your Radicle identity and published to the Radicle network. It is public and permanent.",
                systemImage: "exclamationmark.triangle", isWarning: true
            )
            Toggle(isOn: $isAlways) {
                Text("Always allow this site to write as me, at most 50 times a day").font(.subheadline)
            }
            .promptCard()
            PrimaryActionButton(title: words.yes, systemImage: "signature") { decide(isAlways ? .always : .once) }
            if isRationed {
                Button("Don't, and ask me each time again") { decide(.stop) }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
        }
    }

    private func decide(_ outcome: RadicleWrite.Outcome) {
        prompt.decide(.approved(["outcome": .string(outcome.rawValue)]))
    }

    private var words: (title: String, caption: String, yes: String) {
        switch write.change {
        case .issue: ("Open an issue", "This site asks to open an issue as you", "Open issue")
        case .comment: ("Post a comment", "This site asks to comment on an issue as you", "Post comment")
        case .state: ("Change an issue", "This site asks to change an issue as you", "Change issue")
        case .patchComment: ("Post a comment", "This site asks to comment on a patch as you", "Post comment")
        }
    }

    @ViewBuilder private var content: some View {
        switch write.change {
        case .issue(let title, let description, let labels):
            RadicleFact("Title", title)
            RadicleFact("Description", description)
            ForEach(Array(labels.enumerated()), id: \.offset) { RadicleFact("Label", $1) }
        case .comment(let issue, let body, let replyTo):
            RadicleFact("Issue", issue, isCode: true)
            RadicleFact("Comment", body)
            if let replyTo { RadicleFact("In reply to comment", replyTo, isCode: true) }
        case .state(let issue, let state):
            RadicleFact("Issue", issue, isCode: true)
            RadicleFact("New state", state.rawValue)
        case .patchComment(let patch, let revision, let body):
            RadicleFact("Patch", patch, isCode: true)
            if let revision {
                // Nobody has checked that they belong together.
                RadicleFact("Revision (of this patch, the site says)", revision, isCode: true)
            }
            RadicleFact("Comment", body)
        }
    }
}

// MARK: - Parts

/// What a site has written, whole, with what it is.
private struct RadicleFact: View {
    let label: String
    let text: String
    var isCode = false

    init(_ label: String, _ text: String, isCode: Bool = false) {
        (self.label, self.text, self.isCode) = (label, text, isCode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            PromptText(text: text, isCode: isCode)
        }
    }
}

private struct PromptPoints: View {
    let title: String
    let points: [String]

    init(_ title: String, _ points: [String]) { (self.title, self.points) = (title, points) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline)
            ForEach(points, id: \.self) { Label($0, systemImage: "checkmark").font(.subheadline) }
        }
        .promptCard()
    }
}
