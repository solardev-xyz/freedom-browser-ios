import SwiftUI

/// Why a node that is switched on doesn't run.
struct NodeWaitCard: View {
    @Environment(PhoneWallet.self) private var wallet
    let wait: WalletNodes.Wait

    @State private var isUnlocking = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch wait {
            case .unlock:
                Label("Your node waits for your wallet", systemImage: "lock.fill").font(.callout.weight(.semibold))
                Text("Unlock the wallet once. The node keeps what it needs, and starts by itself from then on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                PrimaryActionButton(title: "Unlock", isWorking: isUnlocking) {
                    guard !isUnlocking else { return }
                    isUnlocking = true
                    failure = nil
                    Task {
                        do { try await wallet.unlock() } catch { failure = WalletFailure.text(error) }
                        isUnlocking = false
                    }
                }
                if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
            case .later:
                Label("Your node couldn't be started yet", systemImage: "clock.fill").font(.callout.weight(.semibold))
                Text("The app tries again by itself.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .promptCard()
    }
}

/// The Swarm node has something of its own, and there is a wallet now.
struct OwnSwarmCard: View {
    @Environment(WalletNodes.self) private var nodes
    let own: WalletNodes.OwnSwarm
    @State private var isAsking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Your node isn't your wallet's yet", systemImage: "questionmark.circle.fill")
                .font(.callout.weight(.semibold))
            Text("It has run by itself so far, and has \(Self.list(own.holdings)). As your wallet's node it can't use that.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Use my wallet's node") { isAsking = true }.buttonStyle(PrimaryActionStyle())
        }
        .promptCard()
        .confirmationDialog("Use your wallet's node?", isPresented: $isAsking, titleVisibility: .visible) {
            Button("Use my wallet's node") { nodes.useWalletForSwarm() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("What the node has of its own isn't lost: it is there again if you delete the wallet from this phone. Until then you can't use it.")
        }
    }

    static func list(_ holdings: WalletNodes.Holdings?) -> String {
        guard let holdings else { return "maybe money or storage of its own: it can't tell right now" }
        var parts: [String] = []
        if holdings.xdai > 0 { parts.append(BalanceFormatter.format(wei: holdings.xdai, symbol: "xDAI")) }
        if holdings.xbzz > 0 { parts.append(BalanceFormatter.bzz(plur: holdings.xbzz)) }
        if holdings.hasChequebook { parts.append("a chequebook") }
        if holdings.batches > 0 { parts.append(holdings.batches == 1 ? "1 storage plan" : "\(holdings.batches) storage plans") }
        return parts.formatted(.list(type: .and).locale(Locale(identifier: "en")))
    }
}

/// Radicle still goes by the identity of another wallet.
struct OldRadicleCard: View {
    @Environment(WalletNodes.self) private var nodes
    let old: WalletNodes.OldRadicle
    @State private var isAsking = false
    @State private var isWorking = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("This identity isn't your wallet's", systemImage: "questionmark.circle.fill")
                .font(.callout.weight(.semibold))
            Text("It comes from a wallet this phone had before. Others on Radicle know you by it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Your wallet's own identity").font(.caption).foregroundStyle(.secondary)
            ExactText(text: old.wallet, style: .caption1)
            PrimaryActionButton(title: "Use my wallet's identity", isWorking: isWorking) { isAsking = true }
            if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
        .promptCard()
        .confirmationDialog("Use your wallet's identity?", isPresented: $isAsking, titleVisibility: .visible) {
            Button("Use my wallet's identity") { use() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("What you did under the old one stays its own. You can only go back to it with the recovery phrase it came from.")
        }
    }

    private func use() {
        isWorking = true
        failure = nil
        Task {
            do { try await nodes.useWalletForRadicle() } catch { failure = WalletFailure.text(error) }
            isWorking = false
        }
    }
}
