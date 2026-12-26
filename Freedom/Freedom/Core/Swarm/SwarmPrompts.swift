import SwiftUI

/// What a site wants of the user's Swarm node, in one sheet for each.
struct SwarmPrompt: View {
    let prompt: CorePrompt
    let question: SwarmQuestion

    var body: some View {
        switch question {
        case .connect: ConnectToSwarm(prompt: prompt)
        case .manifest(let view): ManifestPrompt(prompt: prompt, view: view)
        case .publish(let view): PublishPrompt(prompt: prompt, view: view)
        case .feed(let view): FeedPrompt(prompt: prompt, view: view)
        case .messaging(let view): MessagingPrompt(prompt: prompt, view: view)
        case .share(let view): SharePrompt(prompt: prompt, view: view)
        case .storage(let view): StoragePrompt(prompt: prompt, view: view)
        }
    }
}

private struct ConnectToSwarm: View {
    let prompt: CorePrompt

    var body: some View {
        PromptForm(prompt: prompt, title: "Connect to Swarm", caption: "This site wants to publish through your Swarm node") {
            Text("The site can then upload data and write feeds with your node and your storage. You are still asked each time. You can disconnect it at any time.")
                .font(.caption)
                .foregroundStyle(.secondary)
            PrimaryActionButton(title: "Connect", systemImage: "checkmark") { prompt.decide(.approved([:])) }
        }
    }
}

// MARK: - A manifest

private struct ManifestPrompt: View {
    let prompt: CorePrompt
    let view: ManifestView

    var body: some View {
        PromptForm(
            prompt: prompt, title: view.isUpdate ? "Updated app permissions" : "App permissions",
            caption: view.isUpdate
                ? "This app changed the permissions it declares" : "This app declares the permissions it needs up front",
            no: "Don't allow"
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: view.name).font(.headline)
                if !view.description.isEmpty {
                    Text(verbatim: view.description).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(view.removed) { row in
                    line("\(row.label) removed", "The app doesn't ask for this any more, so it is taken back.", "minus.circle")
                }
                ForEach(view.changed) { row in
                    line(row.label, row.why ?? row.detail ?? "", Self.symbol(for: row.key))
                }
            }
            if view.createsIdentity || view.preservedIdentity {
                Label(
                    view.createsIdentity
                        ? "The app gets a new signing key of its own. Your wallet still has to be unlocked to sign with it."
                        : "The app keeps the signing key it has.",
                    systemImage: "key"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text("Allow all gives these permissions now. Otherwise you are asked each time.")
                .font(.caption)
                .foregroundStyle(.secondary)
            PrimaryActionButton(title: "Allow all", systemImage: "checkmark") { decide("allow") }
            Button("Connect, but ask each time") { decide("individual") }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        }
    }

    private func decide(_ outcome: String) { prompt.decide(.approved(["outcome": .string(outcome)])) }

    private func line(_ title: String, _ detail: String, _ symbol: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.subheadline.weight(.semibold))
                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .promptCard()
    }

    private static func symbol(for capability: String) -> String {
        switch capability {
        case "publish": "square.and.arrow.up"
        case "feeds": "dot.radiowaves.up.forward"
        case "signing": "signature"
        case "messaging": "envelope"
        case "storage": "externaldrive"
        default: "checkmark.circle"
        }
    }
}

// MARK: - Uploads

private struct PublishPrompt: View {
    let prompt: CorePrompt
    let view: PublishView
    @State private var isAlways = false

    var body: some View {
        PromptForm(prompt: prompt, title: "Confirm publish", caption: "This site wants to publish to Swarm") {
            VStack(alignment: .leading, spacing: 12) {
                switch view.content {
                case .data(let type, let name):
                    ApprovalLabeledRow(label: "Content type", value: type ?? "Unknown")
                    if let name { ApprovalLabeledRow(label: "Name", value: name) }
                case .files(let count, let paths):
                    ApprovalLabeledRow(label: "Files", value: "\(count)")
                    ApprovalLabeledRow(
                        label: "Names",
                        value: paths.joined(separator: ", ") + (count > paths.count ? " …and \(count - paths.count) more" : "")
                    )
                case .chunk: ApprovalLabeledRow(label: "Type", value: "Swarm chunk")
                case .signedChunk(let owner):
                    ApprovalLabeledRow(label: "Type", value: "Signed Swarm chunk")
                    if let owner { ApprovalLabeledRow(label: "Signed by", value: owner) }
                }
                ApprovalLabeledRow(label: "Size", value: StampFormatting.bytes(view.size))
            }
            .promptCard()
            Text("It becomes public under its address, uses your storage, and can't be taken back.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ApprovalAutoApproveCard(
                label: "Don't ask again before this site publishes",
                caption: "You can turn this off under Settings → Swarm → Connected sites.",
                isOn: $isAlways
            )
            PrimaryActionButton(title: "Publish", systemImage: "arrow.up.circle") {
                prompt.decide(.approved(["alwaysAllow": .bool(isAlways)]))
            }
        }
    }
}

// MARK: - Feeds and signatures

/// The site's first time also picks the key it signs with.
private struct FeedPrompt: View {
    let prompt: CorePrompt
    let view: FeedView
    @State private var picked: String?
    @State private var isAlways = false

    private var identity: SwarmIdentity? { view.choices.first { $0.id == picked ?? view.active } }

    var body: some View {
        PromptForm(prompt: prompt, title: title, caption: caption) {
            WithOpenWallet {
                if case .sharedSecrets(let keys) = view.use {
                    Text(keys.count == 1 ? "The other key" : "The other keys").font(.caption).foregroundStyle(.secondary)
                    PromptText(text: keys.joined(separator: "\n\n"))
                }
                if case .chunk(let identifier?) = view.use {
                    VStack { ApprovalLabeledRow(label: "Identifier", value: identifier) }.promptCard()
                }
                Text(isEncryption ? "The site's identity" : view.publisher == nil ? "The site signs with" : "The feed's own key").font(.caption).foregroundStyle(.secondary)
                choices
                if let identity, identity.shared == true {
                    PromptNote(
                        view.mayUse(identity)
                            ? "Other sites use this key too, so this site signs as the same owner as they do."
                            : "Other sites use this key too, so it can't sign single chunks for this one. Pick another.",
                        systemImage: "exclamationmark.triangle.fill", isWarning: true
                    )
                }
                ApprovalAutoApproveCard(
                    label: isFeed
                        ? "Don't ask again before this site writes feeds"
                        : "Don't ask again before this site signs or uses its keys",
                    caption: "You can turn this off under Settings → Swarm → Connected sites.",
                    isOn: $isAlways
                )
                if isAlways, let identity, view.isNewToSite(identity) {
                    PromptNote("The site then also uses this key for new feeds, and to sign.", systemImage: "info.circle")
                }
                PrimaryActionButton(
                    title: "Allow", systemImage: "checkmark", isEnabled: identity.map(view.mayUse) == true
                ) {
                    guard let identity else { return }
                    prompt.decide(.approved(["identity": .string(identity.id), "alwaysAllow": .bool(isAlways)]))
                }
            }
        }
    }

    private var isFeed: Bool { if case .feed = view.use { true } else { false } }

    private var isEncryption: Bool {
        switch view.use {
        case .encryptionKey, .sharedSecrets: true
        case .feed, .chunk, .signingIdentity: false
        }
    }

    private var title: String {
        switch view.use {
        case .feed: "Allow feed access"
        case .chunk, .signingIdentity: "Allow signing"
        case .encryptionKey, .sharedSecrets: "Allow encryption key"
        }
    }

    private var caption: String {
        switch view.use {
        case .feed(let name): "This site wants to write " + (name.map { "the feed “\($0)”" } ?? "a feed")
        case .chunk: "This site wants to sign a Swarm chunk with its key, which shows who its publisher is"
        case .signingIdentity: "This site wants to know the address it signs with"
        case .encryptionKey:
            "This site wants its encryption key, which is for this site only, so that others can encrypt to it. "
                + "It can't sign anything."
        case .sharedSecrets(let keys):
            "This site wants to use its encryption key to agree on secret keys with "
                + (keys.count == 1 ? "one other key" : "\(keys.count) other keys") + ", to encrypt to and from them"
        }
    }

    private var choices: some View {
        VStack(spacing: 0) {
            ForEach(view.choices) { choice in
                Button { picked = choice.id } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name(of: choice)).font(.subheadline.weight(.semibold))
                            Text(detail(of: choice)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if choice.id == identity?.id {
                            Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!view.mayUse(choice))
                .opacity(view.mayUse(choice) ? 1 : 0.5)
                .accessibilityAddTraits(choice.id == identity?.id ? .isSelected : [])
                if choice.id != view.choices.last?.id { Divider().padding(.vertical, 10) }
            }
        }
        .promptCard()
    }

    private func name(of choice: SwarmIdentity) -> String {
        if choice.isOfNode { return "Your Swarm node's wallet" }
        return choice.id == view.new.id ? "A new key" : choice.label ?? "This site's key"
    }

    private func detail(of choice: SwarmIdentity) -> String {
        if choice.unavailable == true { return "Belonged to another wallet" }
        let owner = choice.owner.map { " \($0.shortenedHex())" } ?? ""
        return (choice.isOfNode ? "One that is known and has funds." : "For this site only.") + owner
    }
}

// MARK: - Messages

private struct MessagingPrompt: View {
    let prompt: CorePrompt
    let view: MessagingView
    @State private var isAlways = false

    var body: some View {
        PromptForm(prompt: prompt, title: view.isGrant ? "Allow messaging" : "Send message", caption: caption) {
            if view.isGrant { terms }
            if view.topic != nil || view.size != nil {
                VStack(alignment: .leading, spacing: 12) {
                    if let topic = view.topic { ApprovalLabeledRow(label: "Topic", value: topic) }
                    if let size = view.size { ApprovalLabeledRow(label: "Size", value: StampFormatting.bytes(size)) }
                }
                .promptCard()
            }
            if !view.isGrant {
                Text("Sending uses your storage.").font(.caption).foregroundStyle(.secondary)
                ApprovalAutoApproveCard(
                    label: "Don't ask again before this site sends",
                    caption: "You can turn this off under Settings → Swarm → Connected sites.",
                    isOn: $isAlways
                )
            }
            PrimaryActionButton(title: view.isGrant ? "Allow" : "Send", systemImage: "checkmark") {
                prompt.decide(.approved(view.isGrant ? [:] : ["alwaysAllow": .bool(isAlways)]))
            }
        }
    }

    private var caption: String {
        switch view.method {
        case .sendPss: "This site wants to send an encrypted message"
        case .sendGsoc: "This site wants to send a public message"
        case .subscribe: "This site wants to receive messages"
        case .getMessagingIdentity: "This site wants to see your messaging identity"
        default: "This site wants to send and receive messages"
        }
    }

    private var terms: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The SWIP: a provider that uses the node's key says so when it
            // asks.
            Label(
                "It uses your Swarm node's messaging key. Every site you allow this gets the same key, so they could tell that you are the same user.",
                systemImage: "key"
            )
            Label(
                "A site that listens to a topic also gets the messages your node decrypts on it for other sites.",
                systemImage: "eye"
            )
            Label(
                "Listening uses bandwidth while the page is open, and sending uses your storage.",
                systemImage: "antenna.radiowaves.left.and.right"
            )
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .promptCard()
    }
}

// MARK: - What is shared with the user

private struct SharePrompt: View {
    let prompt: CorePrompt
    let view: ShareView
    @State private var isAlways = false

    var body: some View {
        PromptForm(
            prompt: prompt, title: "Open shared content",
            caption: "This site wants to open something encrypted that was shared with your Swarm node"
        ) {
            VStack(alignment: .leading, spacing: 12) {
                ApprovalLabeledRow(label: "Shared by", value: view.address)
                ApprovalLabeledRow(label: "Content", value: view.reference)
                if let path = view.path { ApprovalLabeledRow(label: "Path", value: path) }
                if let timestamp = view.timestamp {
                    ApprovalLabeledRow(
                        label: "As it was on",
                        value: Date(timeIntervalSince1970: timestamp).formatted(date: .abbreviated, time: .shortened)
                    )
                }
            }
            .promptCard()
            Text("The site gets to read it. Your node's key stays with your node.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ApprovalAutoApproveCard(
                label: "Don't ask again for this publisher",
                caption: "The site can then open whatever \(view.address.shortenedHex()) shares with you.",
                isOn: $isAlways
            )
            PrimaryActionButton(title: "Open", systemImage: "lock.open") {
                prompt.decide(.approved(["alwaysAllow": .bool(isAlways)]))
            }
        }
    }
}

// MARK: - Storage

private struct StoragePrompt: View {
    @Environment(PhoneWallet.self) private var wallet
    let prompt: CorePrompt
    let view: StorageView
    @State private var isAlways = false

    var body: some View {
        switch view {
        case .access:
            PromptForm(prompt: prompt, title: "Storage access", caption: "This site wants to provide storage for your node") {
                PromptNote(
                    "The site learns your node's wallet address, which every site that asks sees too. It can then add storage it paid for to your node, and sign you in with that address. Storage it adds is yours: it stays with your node when you leave the site.",
                    systemImage: "externaldrive"
                )
                PrimaryActionButton(title: "Allow", systemImage: "checkmark") { prompt.decide(.approved([:])) }
            }
        case .add(let batch):
            PromptForm(prompt: prompt, title: "Add storage", caption: "This site wants to add storage it paid for") {
                rows(of: batch)
                if !batch.verified {
                    PromptNote(
                        "Only one Gnosis source answered, so the size and the date aren't verified. Your node checks both again before it uses the storage.",
                        systemImage: "exclamationmark.triangle.fill", isWarning: true
                    )
                }
                if batch.mayBeClaimed == true {
                    PromptNote(
                        "Another site may be using this storage already. What either of them uploads takes room from the other.",
                        systemImage: "exclamationmark.triangle.fill", isWarning: true
                    )
                }
                PromptNote(
                    "The storage is yours and stays with your node."
                        + (batch.relayHost == nil ? "" : " \(batch.relayHost ?? "") sees what you upload with it, so encrypt what is private."),
                    systemImage: "externaldrive"
                )
                always
                allow
            }
        case .signIn:
            PromptForm(prompt: prompt, title: "Sign in", caption: "This site wants you to sign in with your node's wallet") {
                PromptNote(
                    "This proves to the site that the wallet your storage belongs to is yours. Freedom writes what is signed, and the site can't change it.",
                    systemImage: "signature"
                )
                always
                allow
            }
        }
    }

    private func rows(of batch: StorageView.Batch) -> some View {
        VStack(spacing: 10) {
            ApprovalLabeledRow(label: "Size", value: StampFormatting.bytes(Int(batch.capacityBytes)))
            ApprovalLabeledRow(label: "Paid until", value: Self.day(batch.expiresAt))
            if let host = batch.relayHost { ApprovalLabeledRow(label: "Uploads through", value: host) }
        }
        .promptCard()
    }

    static func day(_ iso: String?) -> String {
        guard let iso, let date = try? Date(iso, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        else { return "Unknown" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private var always: some View {
        ApprovalAutoApproveCard(
            label: "Don't ask this site again",
            caption: "For signing in, and for storage it has added before. You are still asked about new storage. You can turn this off under Settings → Swarm → Connected sites.",
            isOn: $isAlways
        )
    }

    private var allow: some View {
        PrimaryActionButton(title: "Allow", systemImage: "checkmark") {
            prompt.decide(.approved(["alwaysAllow": .bool(isAlways)]))
        }
    }
}
