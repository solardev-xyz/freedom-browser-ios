import BigInt
import SwiftUI

@MainActor
struct WalletHomeView: View {
    @Environment(PhoneWallet.self) private var wallet
    @Environment(ChainStore.self) private var chainStore
    @Environment(SiteConnections.self) private var sites
    @Environment(TabStore.self) private var tabStore
    @Environment(PairedBrowser.self) private var pairedBrowser
    @Environment(Payments.self) private var payments
    @Environment(WalletBalanceStore.self) private var balances

    @AppStorage(WalletDefaults.activeChainID) private var activeChainID: Int = Chain.defaultChain.id

    /// For whom the user has heard that the phrase is worth writing down.
    @AppStorage(PhraseReminder.key) private var phraseSettled = ""
    @State private var reveal = PhraseReveal()

    /// The connection of the site in the active tab, if it has one.
    private var activeSite: (origin: OriginIdentity, connection: SiteConnection)? {
        guard let origin = tabStore.activeTab?.displayURL.flatMap(OriginIdentity.init(page:)),
              let connection = sites[origin.key] else { return nil }
        return (origin, connection)
    }

    @State private var assetsState: AssetsState = .loading
    @State private var balanceRefreshGeneration: Int = 0

    private struct AssetEntry: Equatable {
        let token: Token
        let balance: BigUInt
    }

    private enum AssetsState: Equatable {
        case loading
        case loaded([AssetEntry])
        case failed
    }

    private var activeChain: Chain {
        chainStore.chain(id: activeChainID) ?? Chain.defaultChain
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let main = wallet.accounts.first, PhraseReminder.isDue(for: main.address, settled: phraseSettled) {
                    phraseReminder(main.address)
                }
                walletRow
                chainPicker
                assetsCard
                sendReceiveButtons
                activityRow
                connectBrowserRow
                activeTabSiteCard
            }
            .padding(20)
        }
        // `.task(id:)` auto-cancels the previous run on chain change and on
        // view disappearance — no manual Task handle needed, no stale
        // `balance = .loaded(...)` clobbering after the user swipes away.
        // No `.refreshable` here: pull-to-refresh inside an iOS sheet has a
        // gesture-arbiter conflict with drag-to-dismiss that cancels the
        // refresh task. Refresh is button-driven instead (see balanceCard).
        .task(id: "\(activeChainID)/\(wallet.activeAccount?.address ?? "")") {
            await refreshAssets(force: false)
        }
        .revealsPhrase(reveal)
    }

    private func phraseReminder(_ address: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Write down your recovery phrase", systemImage: "key.fill").font(.subheadline.weight(.semibold))
            Text("It brings your wallet back without this phone and without iCloud. Keep it on paper, where nobody finds it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Show it") { Task { await reveal.show(wallet) } }.buttonStyle(.borderedProminent)
                Button("Not now") { PhraseReminder.settle(address) }.buttonStyle(.bordered)
            }
            .controlSize(.small)
            if let failure = reveal.failure { Text(failure).font(.caption).foregroundStyle(.red) }
        }
        .promptCard()
    }

    private var sendReceiveButtons: some View {
        HStack(spacing: 12) {
            NavigationLink {
                SendFlowView(chain: activeChain)
            } label: {
                Label("Send", systemImage: "arrow.up.right")
            }
            .buttonStyle(PrimaryActionStyle())
            NavigationLink {
                ReceiveView()
            } label: {
                Label("Receive", systemImage: "arrow.down.left")
            }
            .buttonStyle(PrimaryActionStyle())
        }
    }

    /// Every payment this wallet sent, and those that still wait.
    private var activityRow: some View {
        NavigationLink {
            WalletActivityView()
        } label: {
            HStack {
                Label("Activity", systemImage: "clock.arrow.circlepath")
                Spacer()
                if !payments.waiting.isEmpty {
                    Text("\(payments.waiting.count) waiting")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                } else if let latest = payments.history.first {
                    Text(SwarmPublishHistoryFormatting.relativeTime(latest.created))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    /// Openlv remote signing: scan the desktop browser's QR and approve
    /// its requests here. Shows live status once a session is up.
    private var connectBrowserRow: some View {
        NavigationLink {
            ConnectBrowserView()
        } label: {
            HStack {
                Label("Scan from Freedom desktop", systemImage: "qrcode.viewfinder")
                Spacer()
                if pairedBrowser.isActive {
                    Circle()
                        .fill(.green)
                        .frame(width: 8, height: 8)
                    Text("Connected")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    /// Which wallet the app acts as (desktop "multiple accounts"): the
    /// Send screen's asset-picker shape — a row that pushes the list.
    private var walletRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Wallet").font(.caption).foregroundStyle(.secondary)
            NavigationLink {
                WalletsListView()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: wallet.activeIndex == 0 ? "wallet.bifold.fill" : "wallet.bifold")
                        .font(.title3)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(wallet.activeAccount?.name ?? "").font(.callout.weight(.semibold)).foregroundStyle(.primary)
                        Text(wallet.activeAccount.map { Hex.checksummed($0.address).shortenedHex() } ?? "")
                            .font(.caption2).monospaced().foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding()
                .frame(maxWidth: .infinity)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Wallet: \(wallet.activeAccount?.name ?? "")")
        }
    }

    private var chainPicker: some View {
        // Custom Binding routes the write through `WalletDefaults.setActiveChainID`
        // so the notification posts from one place, as for a site's switch.
        let binding = Binding(
            get: { activeChainID },
            set: { WalletDefaults.setActiveChainID($0) }
        )
        return Picker("Chain", selection: binding) {
            ForEach(chainStore.allChains()) { chain in
                Text(chain.displayName).tag(chain.id)
            }
        }
        .pickerStyle(.segmented)
    }

    private var assetsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Assets").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await refreshAssets(force: true) }
                } label: {
                    if balances.isRefreshing(activeChain) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.borderless)
                .disabled(balances.isRefreshing(activeChain))
                .accessibilityLabel("Refresh balances")
            }
            assetsCardBody
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var assetsCardBody: some View {
        switch assetsState {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, alignment: .leading)
        case .failed:
            Label("Couldn't load balances.", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        case .loaded(let entries):
            if entries.isEmpty {
                Text("No assets on \(activeChain.displayName).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.token.id) { index, entry in
                        NavigationLink {
                            SendFlowView(chain: activeChain, asset: entry.token)
                        } label: {
                            AssetRow(token: entry.token, balance: entry.balance)
                        }
                        .buttonStyle(.plain)
                        if index < entries.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var activeTabSiteCard: some View {
        if let (origin, site) = activeSite {
            let host = tabStore.activeTab?.displayURL?.host
            VStack(alignment: .leading, spacing: 8) {
                Text("This site").font(.caption).foregroundStyle(.secondary)
                NavigationLink {
                    ConnectedSiteDetailView(origin: origin, host: host)
                } label: {
                    siteCardRow(origin: origin, host: host, isAuto: site.signsAlways || !site.rules.isEmpty)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func siteCardRow(origin: OriginIdentity, host: String?, isAuto: Bool) -> some View {
        HStack(spacing: 12) {
            FaviconView(host: host, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(origin.displayString)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("Connected").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if isAuto {
                Text("auto")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(Capsule())
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding()
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Cached balances show at once; the network refresh is silent
    /// unless nothing is cached yet. `force` skips the store's
    /// minimum-interval reuse (the refresh button).
    private func refreshAssets(force: Bool) async {
        guard let addressString = wallet.activeAccount?.address else { return assetsState = .failed }
        // Snapshot chain so a mid-flight switch doesn't mis-format the
        // result against the new chain's tokens; generation token
        // discards stale terminal writes.
        balanceRefreshGeneration += 1
        let generation = balanceRefreshGeneration
        let chain = activeChain
        let tokens = TokenRegistry.tokens(for: chain)

        if balances.holder == addressString, let cached = balances.balances(on: chain) {
            assetsState = .loaded(Self.entries(from: cached, tokens: tokens))
        } else {
            assetsState = .loading
        }
        let result = await balances.refresh(
            holder: addressString, chain: chain, tokens: tokens, minInterval: force ? 0 : WalletBalanceStore.defaultMinInterval
        )
        guard generation == balanceRefreshGeneration else { return }
        if let result {
            assetsState = .loaded(Self.entries(from: result, tokens: tokens))
        } else if case .loading = assetsState {
            assetsState = .failed
        }
    }

    /// Preserve the registry's declared order (native first); skip
    /// missing entries (call failed) and zero balances per the
    /// "empty wallet stays empty" UI rule.
    private static func entries(from result: [Token: BigUInt], tokens: [Token]) -> [AssetEntry] {
        tokens.compactMap { token in
            guard let balance = result[token], balance > 0 else { return nil }
            return AssetEntry(token: token, balance: balance)
        }
    }

}
