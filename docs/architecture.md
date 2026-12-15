# Freedom Browser — Architecture & Development Journal

Snapshot of the iOS Freedom Browser codebase.
This document exists so the next person (or future-you) can pick up the thread without rebuilding context from scratch. It covers:

1. What the product is and how the pieces fit together
2. Every non-obvious engineering decision made so far, and why
3. What's missing before this can ship to users

> **Progress pointer:** the M1 / M2 material below covers the xcframework pipeline and the bzz scheme handler. M3 (full browser UI) and M4 (ENS resolution) landed afterward and are covered at the end of this file. For the security model and algorithm of ENS resolution specifically, see [`docs/ens-resolution.md`](./ens-resolution.md).

---

## 1. What Freedom Browser is

A native iOS app that browses websites hosted on the [Swarm](https://ethswarm.org) decentralized storage network. There is no remote gateway — the app embeds a full Bee (Swarm) light node inside the app process. A user navigating to `bzz://<hash>/index.html` pulls content peer-to-peer over libp2p/QUIC from the Swarm network directly to their device.

**Why this is non-trivial**: Bee is a ~500 kLOC Go codebase (libp2p + QUIC + Ethereum + pion/WebRTC + pebble/leveldb). Making that run inside an iOS app, talk to Swarm mainnet, and serve content to a WKWebView is the interesting part.

---

## 2. Repo layout

The work spans four sibling directories under `/Users/florian/Git/freedom-dev/nodes/`:

```
nodes/
├── bee-lite-java/         ← Go wrapper over Solar-Punk-Ltd/bee-lite.
│                             Builds the Mobile.xcframework consumed by iOS.
│                             (Despite the name, it's now bound for iOS too.)
│                             Fork of github.com/Solar-Punk-Ltd/bee-lite-java
│                             on branch `ios-build-target`.
│
├── swarm-mobile-android/  ← Upstream reference Android app from Solar-Punk.
│                             Not modified by us; serves as a structural
│                             template for what Freedom does on iOS.
│
├── ios-probe/             ← Throwaway SwiftUI iOS app used to validate the
│                             Go↔Swift bridge end-to-end before investing in
│                             the real app. Reached 135 peers on Swarm
│                             mainnet from the iOS Simulator. Now dormant.
│
└── swarm-mobile-ios/      ← THIS REPO. The actual Freedom Browser iOS app.
```

**Git remotes**

- `bee-lite-java` — `origin` = your fork (`flotob/bee-lite-java`), `upstream` = Solar-Punk. Current branch `ios-build-target`, single commit ahead of `upstream/main` (`bad45ae`: "feat: add iOS xcframework build target").
- `swarm-mobile-ios` — `origin` = `flotob/swarm-mobile-ios`. Not yet pushed.
- `ios-probe` — local-only, no remote.

---

## 3. The xcframework pipeline (`bee-lite-java`)

`Solar-Punk-Ltd/bee-lite` is a thin Go library that wraps the full Bee node as a single `Beelite` struct (`Start`, `GetBzz`, `AddFileBzz`, `BuyStamp`, etc.). `bee-lite-java` is a gomobile-bind-friendly wrapper around that — exports a `MobileNode` interface with types that conform to gomobile's type restrictions.

Originally it only built for Android (`make build` → `mobile.aar`). We added iOS support:

### The build

```
make build-ios
  → go mod tidy && gomobile init
  → gomobile bind -target=ios,iossimulator -ldflags="-checklinkname=0" \
                  -o ./build/Mobile.xcframework
```

Output: `bee-lite-java/build/Mobile.xcframework` (304 MB). Contains:

- `ios-arm64/` — device, arm64 only (102 MB)
- `ios-arm64_x86_64-simulator/` — simulator, fat arm64+x86_64 (202 MB)

Xcode picks the right slice per build destination. Only one slice ships in the final `.app` bundle. Device-only IPA after stripping likely 50–90 MB.

### Non-obvious gotchas we hit

**gomobile emits `byte` (not a valid Obj-C type) for Go's `uint8`.** It's a known bug in `golang.org/x/mobile/bind/genobjc.go:1309` — the comment there even admits "the alias is lost". We worked around it by changing all scalar `byte`/`uint8` fields in the public API to `int32`:
- `StampData.BatchDepth`, `StampData.BucketDepth`
- `MobileNodeImp.Upload` and interface `MobileNode.Upload`'s `rLevel` parameter
- Internal `getRedundancyLevel` helper signature

`[]byte` is fine (maps to `NSData`), so file content payloads were untouched.

**Obj-C selectors encode parameter names.** The interface `MobileNode.Upload` had `rLevel` while the implementation `MobileNodeImp.Upload` had `redundancyLevel`. Swift-visible via Obj-C, this becomes two distinct selectors, and the impl fails to conform to the protocol. Fix: unify the names.

**Go `net` package needs `libresolv` on iOS.** Linker errors for `_res_9_nclose`, `_res_9_ninit`, `_res_9_nsearch`. These are BSD DNS resolver functions. Resolved by adding `.linkedLibrary("resolv")` to SwarmKit's `Package.swift`. (The probe app had to add `libresolv.tbd` manually; the package hides that from app targets now.)

**Xcode full install required, not just Command Line Tools.** `xcode-select` had to be pointed at `/Applications/Xcode.app/Contents/Developer`. Xcode.app itself must be installed.

### If bee-lite upstream gets bumped

When `Solar-Punk-Ltd/bee-lite` ships a new version and we want to pick it up:

1. In `bee-lite-java`, `go get github.com/Solar-Punk-Ltd/bee-lite@<new-version>` and `go mod tidy`.
2. Re-run `make build-ios`.
3. iOS app re-builds against the new xcframework transparently (relative path reference in `Package.swift`).

If upstream bee adds new methods you want to expose, you'd also update `mobile-wrapper.go` and remember that any new `byte`/`uint8` scalar or parameter-name mismatch will bite again.

---

## 4. SwarmKit — the Swift layer (`swarm-mobile-ios/Packages/SwarmKit/`)

A local Swift Package that wraps the xcframework and exposes a clean Swift API. Exists so app code never touches the auto-generated `MobileXxx` types directly.

### Structure

```
Packages/SwarmKit/
├── Package.swift                    (iOS 17, binaryTarget, linkerSettings)
└── Sources/SwarmKit/
    └── SwarmNode.swift              (public API)
```

### Key points in `Package.swift`

```swift
.binaryTarget(
    name: "Mobile",
    path: "../../../bee-lite-java/build/Mobile.xcframework"
),
.target(
    name: "SwarmKit",
    dependencies: ["Mobile"],
    linkerSettings: [.linkedLibrary("resolv")]
)
```

The `Mobile` binary target points at the sibling `bee-lite-java/build/` by relative path. The `resolv` link is declared once here so downstream app targets don't need to add `libresolv.tbd` manually.

### Public API

```swift
@MainActor @Observable
public final class SwarmNode {
    public private(set) var status: SwarmStatus       // idle, starting, running, ...
    public private(set) var peerCount: Int
    public private(set) var walletAddress: String
    public private(set) var log: [String]

    public init()
    public static func defaultDataDir() -> URL
    public func start(_ config: SwarmConfig)
    public func stop()
    public func download(hash: String) async throws -> SwarmFile
}

public struct SwarmConfig: Sendable {
    public var dataDir: URL
    public var password: String
    public var rpcEndpoint: String?   // nil → ultra-light mode
    public var bootnodes: String
    public var mainnet: Bool
    public var networkID: Int64
}

public struct SwarmFile: Sendable { public let name: String; public let data: Data }

public enum SwarmError: LocalizedError { case notRunning, notFound }
```

Design rationale:

- **`@Observable`** (iOS 17+) not `ObservableObject`. Cleaner call sites (`.environment(swarm)` + `@Environment(SwarmNode.self)`) and no `@Published` ceremony.
- **`@MainActor`** on the whole class. All state is UI-facing; letting Swift enforce single-actor access prevents data races. Background work (node startup, polling, `download`) is explicitly detached via `Task.detached` / `DispatchQueue.global().async` + `withUnsafeThrowingContinuation`.
- **`download(hash:)` is kept** even though M2 no longer uses it — the `BzzSchemeHandler` path is now the main route. `download()` remains useful for programmatic save-to-disk flows later (e.g. "Download this file" from a browser context menu).

---

## 5. The Freedom app (`swarm-mobile-ios/Freedom/`)

Standard iOS App target, SwiftUI, bundle `com.browser.Freedom`, min iOS 17.

### Files (main sources only)

```
Freedom/Freedom/
├── FreedomApp.swift         ← @main entry. Owns the SwarmNode, starts it
│                               on first appearance, injects via environment.
├── ContentView.swift        ← Top status bar, URL input, content area.
├── BrowserWebView.swift     ← UIViewRepresentable over WKWebView.
│                               Registers the bzz:// scheme handler on the
│                               WKWebViewConfiguration.
└── BzzSchemeHandler.swift   ← WKURLSchemeHandler. Translates bzz:// URLs
                                to http://127.0.0.1:1633/bzz/... and proxies
                                the bee HTTP API response back to WebKit.
```

### How a page load flows today

1. User hits **Go** → `ContentView.load()` parses the input into a `bzz://<hash>[/path]` URL and stores it in `@State currentURL`.
2. `BrowserWebView.updateUIView` notices the URL change, calls `webView.load(URLRequest(url: bzzURL))`.
3. WKWebView internally routes the request to our `BzzSchemeHandler.webView(_:start:)` because `bzz` is a registered custom scheme on its configuration.
4. The handler rewrites `bzz://<hash>/<path>` → `http://127.0.0.1:1633/bzz/<hash>/<path>` and hits the bee-lite HTTP API (already listening in-process on 1633).
5. Bee resolves the manifest, walks to the path, streams bytes + content type back.
6. Handler forwards those via `urlSchemeTask.didReceive(response)` + `didReceive(data)` + `didFinish()`.
7. Every subresource (CSS, JS, `<img>`, sub-page `<a>` clicks) recurses through the same path.

The crucial insight that made M2 a two-hour task instead of a two-day fork-of-bee-lite is: **bee-lite already runs the full Bee HTTP API on 127.0.0.1:1633** (default `APIAddr: ":1633"` in bee-lite's `start.go`). We don't need to expose a path-aware download method through gomobile — bee is already serving `/bzz/{hash}/{path}` locally.

### Current limitations

- **Single hardcoded password**. `"freedom-default"`. Usable for reads; for writes (upload/publish) we'd need real key management.
- **No browser chrome.** No back/forward/reload, no tabs, no history, no bookmarks. One URL at a time.
- **`rpcEndpoint == nil` means no chain access**: no chequebook, no SWAP payments, read-only. SwarmKit still allows it; Freedom always passes the pinned Gnosis RPC since the always-RPC cleanup (ant has no light/ultra-light modes; the chain transport routes the node's requests through the chain-data router).
- **No background execution strategy.** The app only runs while foregrounded. iOS backgrounds the process, libp2p connections die. Re-opening the app starts a fresh discovery cycle.
- **Simulator proven, device untested.** No technical reason device shouldn't work — no simulator-specific code paths — but we haven't verified.
- **Hash collision with the probe.** Both apps want port 1633. Running two at once on the same simulator fails; keep only one installed.

---

## 6. End-to-end build pipeline

```
┌─────────────────────────────────────────────────────────────────────┐
│ Solar-Punk-Ltd/bee-lite (Go module on GitHub, v0.0.13)              │
│   ├── core bee node as Beelite struct                               │
│   └── libp2p, geth, pion, quic-go, etc. (giant dep tree)            │
└─────────────────────────┬───────────────────────────────────────────┘
                          │  go mod require
                          ▼
┌─────────────────────────────────────────────────────────────────────┐
│ bee-lite-java/ (Go, our fork of Solar-Punk-Ltd/bee-lite-java)       │
│   ├── MobileNode interface (mobile-wrapper.go, types.go, ...)       │
│   └── `make build-ios` → gomobile bind -target=ios,iossimulator     │
└─────────────────────────┬───────────────────────────────────────────┘
                          │  writes
                          ▼
┌─────────────────────────────────────────────────────────────────────┐
│ bee-lite-java/build/Mobile.xcframework (304 MB, NOT committed)      │
│   ├── ios-arm64/Mobile.framework        (device, 102 MB)            │
│   └── ios-arm64_x86_64-simulator/...    (simulator, 202 MB)         │
└─────────────────────────┬───────────────────────────────────────────┘
                          │  binaryTarget path = "../../../bee-lite-java/build/..."
                          ▼
┌─────────────────────────────────────────────────────────────────────┐
│ swarm-mobile-ios/Packages/SwarmKit/                                 │
│   Swift Package wrapping Mobile.xcframework + links libresolv       │
└─────────────────────────┬───────────────────────────────────────────┘
                          │  local package dependency
                          ▼
┌─────────────────────────────────────────────────────────────────────┐
│ swarm-mobile-ios/Freedom/ (Xcode app target)                        │
│   SwiftUI UI + WKWebView + BzzSchemeHandler                         │
│   → .app bundle → iOS Simulator / device                            │
└─────────────────────────────────────────────────────────────────────┘
```

### Clone-from-scratch recipe

```bash
# 1. Clone both repos as siblings
cd ~/some-parent-dir
git clone git@github.com:flotob/bee-lite-java.git
git clone git@github.com:flotob/swarm-mobile-ios.git

cd bee-lite-java
git checkout ios-build-target

# 2. Ensure toolchain
brew install go
go install golang.org/x/mobile/cmd/gomobile@latest
# Xcode full install + `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`

# 3. Build the xcframework (takes ~20 min first time)
export PATH="$HOME/go/bin:$PATH"
make build-ios

# 4. Open Xcode and build
cd ../swarm-mobile-ios/Freedom
open Freedom.xcodeproj
# ⌘R
```

This only works if both repos are siblings. The `binaryTarget` path is relative.

---

## 7. Productization roadmap

Work remaining before this is something real users could install from the App Store.

### M3 — Browser essentials (next likely milestone)

- **Navigation controls**: back, forward, reload, stop. WKWebView provides the APIs; just need UI.
- **Address bar improvements**: show current URL, allow editing, handle page-load progress.
- **Tabs**: multiple concurrent pages. SwiftData-persisted list of `Tab(id, url, title)`.
- **History**: persist visited pages + titles. SwiftData model.
- **Bookmarks**: SwiftData model, simple UI.
- **Homepage / new tab page**: bookmarked hashes, recently visited.

### M4 — Platform maturity

- **Wallet / key management**. Replace hardcoded `"freedom-default"` password with a real secret derived and stored in Keychain. If we support uploads, also Keychain the Ethereum signing key.
- **Background execution strategy**. Pick one:
  - *Foreground-only*: accept that the node restarts every launch. Simplest. Arguably correct for a browser (you're not browsing in your pocket).
  - *`BGProcessingTask`*: keep the node alive during short background windows iOS grants. Worth it if we need to complete long uploads.
  - *No "foreground service" equivalent on iOS* — unlike Android, we can't keep the node alive indefinitely in background.
- **Privacy manifest** (`PrivacyInfo.xcprivacy`). Required for App Store submission (2024+). We'll need to declare what data types the app accesses and why. Most of ours is local-only, but we read `FileManager` paths.
- **App Transport Security**. Currently works because `localhost` is exempt from default ATS rules. If we ever point bee's API at a non-127.0.0.1 address, we'd need ATS exceptions in `Info.plist`.
- **Permissions / capabilities**. Probably none needed beyond "Outgoing Connections" (automatic). No camera, no location, no mic.
- **Code signing & provisioning**. Right now it builds with your personal team for Simulator. For device testing → personal team + free provisioning profile (7-day expiry). For TestFlight → paid Apple Developer account, real provisioning profile, signed distribution build.
- **App Store metadata**. Icon, launch screen, screenshots, description, keywords, support URL, privacy URL, age rating. App icon especially — currently using the Xcode placeholder.
- **Binary size**. `.ipa` on the order of 50–90 MB post-Apple-thinning. Acceptable but large. Things to explore:
  - Strip debug symbols aggressively on release builds (`-ldflags="-s -w"` in the gomobile invocation).
  - Audit bee-lite for unused features we can compile out (does the embedded node actually need `pion/webrtc`? Feed subsystem?). Each removed import shrinks the binary.
  - iOS App Thinning handles device-specific stripping automatically once submitted.

### M5 — xcframework distribution

Today the iOS repo cannot be built in isolation — it needs `bee-lite-java/build/Mobile.xcframework` to exist on disk at a sibling path. Fine for solo dev, broken for any collaborator or CI.

Plan:

1. Publish built xcframeworks as versioned releases on `flotob/bee-lite-java` (or wherever we end up hosting). Attach the `.xcframework` as a zipped release asset.
2. Switch `Packages/SwarmKit/Package.swift`'s binary target to a URL + checksum:
   ```swift
   .binaryTarget(
       name: "Mobile",
       url: "https://github.com/flotob/bee-lite-java/releases/download/v0.0.1-ios/Mobile.xcframework.zip",
       checksum: "<sha256>"
   )
   ```
   SwiftPM will download and cache on first build. Repo becomes clone-and-build.
3. CI: GitHub Action on bee-lite-java that runs `make build-ios` on a macOS runner, zips, uploads to the release. Then SwarmKit bumps the version + checksum in one commit.

Risk: GitHub Releases has a 2 GB per-asset limit. 304 MB zipped is ~150 MB, well under.

Alternative if the xcframework gets much bigger: host on S3 / Cloudflare R2.

### M6 — Beyond browsing

Freedom Browser is the first use case. The SwarmKit layer is designed so other Swarm-native iOS apps could reuse it. Natural follow-ons:

- **Publishing**: upload a site from the phone. Requires light mode (chequebook, stamps) and Ethereum signing. Shipped: see `docs/swarm-publishing.md`; storage plans are bought node-side with plain xDAI through ant's `ant_storage_*` calls (`docs/swarm-storage-funding.md`).
- **Feeds**: Swarm Feed subscription (mutable pointers into immutable content). Requires wrapping `bee-lite.AddFeed` / feed lookup.
- **Access control**: ACT (Access Control Trie) encrypted content. Already supported in bee-lite (`actDecryptionHandler`), not yet exposed through our wrapper.

---

## 8. Upstream contribution possibilities

Two latent PRs sitting in our work, not yet filed:

### `Solar-Punk-Ltd/bee-lite-java`

A PR of our `ios-build-target` branch would add an iOS build target to upstream. **But it includes the `byte`/`uint8` → `int32` breaking change**, which upstream may not want (Android callers have to update too, and there's a known ReactNative consumer in the wild per `mobile-wrapper.go:181`). A cleaner path for a PR:

- Keep `uint8` in the Go source.
- Include a `replace` directive in `go.mod` pointing to a patched gomobile fork that emits `uint8_t` instead of `byte`.
- Or submit the 1-line fix to `golang.org/x/mobile` first (see below) and wait for it to merge.

We chose the `int32` route for speed — we don't care about preserving the Android aar's Java-`byte` API. If we ever want to upstream cleanly, we revisit.

### `golang.org/x/mobile`

One-line fix in `bind/genobjc.go:1309`:

```diff
- case types.Uint8:
-     // byte is an alias of uint8, and the alias is lost.
-     return "byte"
+ case types.Uint8:
+     return "uint8_t"
```

The matching `case elem == "byte"` check a few lines down (for `[]byte` → `NSData`) would need updating too to match against `"uint8_t"`. ~3 line patch. Would fix this class of bug for every Go project that binds to iOS with gomobile.

---

## 9. Key commits

- `bee-lite-java@bad45ae` — iOS build target added, byte→int32 fix, Obj-C selector param-name unification.
- `swarm-mobile-ios@a5f3d79` — initial SwarmKit scaffold.
- `swarm-mobile-ios@aa49aed` — M1: fetch-a-hash, render as HTML via `loadHTMLString`.
- `swarm-mobile-ios@73efa98` — M2: `bzz://` URL scheme handler; full asset resolution via bee's local HTTP API.

---

## 10. Operating notes

**Port 1633**. Bee's default HTTP API port. Only one instance at a time. If switching between `ios-probe` and `Freedom` in the Simulator, force-quit the previous app (swipe up in Simulator's app switcher, or delete the app) before launching the next one — otherwise the second node's `HTTP listen` fails silently and `bzz://` requests get refused connections.

**Simulator keyboard paste**. Menu `I/O → Keyboard → Connect Hardware Keyboard` (⇧⌘K) — otherwise ⌘V doesn't work inside text fields.

**Rebuilding the xcframework**. Run `make build-ios` in `bee-lite-java/`. First run after `go clean -cache` takes ~20 min. Incremental rebuilds after a small source change: <1 min (Go caches most compiles; only the final gomobile-bind step re-runs).

---

## 11. M3 — Browser UI

Built in six incremental milestones, each committed separately:

- **M3.1** — single-tab chrome (back/forward/reload, share, address bar, node-status row, progress indicator).
- **M3.2** — multi-tab with SwiftData persistence. `TabRecord` @Model holds the URL / title / snapshot; `BrowserTab` holds the live `WKWebView`. `TabStore` maps record IDs to live tabs and handles activation / capture-on-background / close. `BrowserWebView(tab:).id(tab.recordID)` forces SwiftUI to recreate the representable on tab switch — otherwise it reuses the prior tab's `WKWebView` and shows the wrong page.
- **M3.3** — browsing history. `HistoryEntry` @Model, `HistoryStore` with 5-minute dedup on `record(url:title:)`, day-grouped `HistoryView` sheet.
- **M3.4** — bookmarks. `Bookmark` @Model with `@Attribute(.unique) var id`, `BookmarkStore.toggle`, reactive `@Query allBookmarks` in `ContentView` drives the star icon's fill state. SwiftData's `#Predicate` is flaky for `URL` equality on iOS 17 — we filter in Swift instead. 2026-10-02 (desktop parity): `Bookmark.sortIndex` + `Bookmark.order` (manual order, newest on top, legacy rows at 0 fall back to `createdAt`), `BookmarkStore.update/move/ordered`, Safari-style `BookmarksView` (swipe/long-press Edit, Edit mode drags and taps open `BookmarkEditView` with title + address validated by `BrowserURL.parse`).
- **M3.5** — home / new-tab page. Bookmarks, Recent, Explore sections. Explore has one hand-curated entry (`Swarmit`) in `ExploreEntry.mainnetCurated`.
- **M3.6** — history polish: URL dedup via `recentDistinct`, `.searchable` on history, address-bar autocomplete dropdown that overlays (doesn't push content).
- **M3.7** — favicons. `FaviconStore` caches decoded `UIImage`s in memory, persists raw bytes via SwiftData. `FaviconView(host:)` renders the cached image or a globe placeholder. JS-extracted `<link rel="icon">` with `/favicon.ico` fallback; `bzz://` scheme is translated to `localhost:1633/bzz/...` via the existing `BzzSchemeHandler.localHTTPURL(for:)` helper.

### Non-obvious decisions

**KVO → `MainActor.assumeIsolated`.** `WKWebView` posts KVO on the main thread. Inside each observation closure we call `MainActor.assumeIsolated { ... }` rather than bouncing through `Task { @MainActor in ... }` — the assume keeps us synchronous and cheap. Writes are guarded by value-change checks (`guard self.url != wv.url else { return }`) because `@Observable` invalidates downstream views on every setter call regardless of the new value.

**Scene-phase `.inactive` is transient** (Control Center opens, etc.). We snapshot tabs only on `.background`.

**`@Query private var allBookmarks` drives the star-button fill state** — any bookmark toggle flips the icon instantly with no manual invalidation.

---

## 12. M4 — ENS resolution

Twelve milestones (M4.1 through M4.12). Turns input like `vitalik.eth` or `ens://foo.eth` into a navigable `bzz://<hash>` URL, with cross-provider consensus against lying or stale public Ethereum RPCs.

**Full writeup**: [`docs/ens-resolution.md`](./ens-resolution.md) — covers the algorithm, the Swift file map, the trust-tier TTLs, and the UI surface.

### The security-critical shape

- **ENSIP-15 normalization** via `adraffy/ENSNormalize.swift` (first-party Swift port of `@adraffy/ens-normalize.js` by the same author).
- **Universal Resolver contract** at `0xeEeE…eEeE` — one call replaces `registry → supportsWildcard → contenthash`. We call it directly via JSON-RPC (EIP-1898 block-hash pinning), bypassing `web3.swift`'s `EthereumClient` because its `EthereumBlock` enum doesn't surface hash tags.
- **Anchor corroboration**: median head across ≥3 providers, hash agreement at `median − safetyDepth` with a plurality-plus-strict-majority threshold (not just user-M — attacker-plurality is in scope).
- **Quorum wave**: K parallel legs, NO_RESOLVER / NO_CONTENTHASH bucket separately, early-resolve on M agreement, second-wave escalation only on all-errored.
- **Trust tiers** propagate through `ENSResolver.consensusResolve`'s result and surface as: green/blue/amber/red shield in the address bar (`TrustShield.swift`), and full-webArea interstitials for unverified (`blockUnverifiedEns` gated with "Continue once"), conflict, and anchorDisagreement (`ENSInterstitial.swift`).

### Dependency surface after M4

Added to the Xcode project's Swift Package Manager graph, pinned to specific commit SHAs:

- `argentlabs/web3.swift` (Ethereum RPC + ABI + keccak). With workaround: `GigaBitcoin/secp256k1.swift` transitively pinned to `0.19.0` because `0.20+` renamed the product from `secp256k1` to `P256K` and web3.swift hasn't caught up (upstream issue #388, open PR #379).
- `adraffy/ENSNormalize.swift` (ENSIP-15 normalization).

Both are pinned by SHA, not version — a future repo compromise can't silently swap our dependency mid-flight. Bumps require manual review + a commit.

### Navigation flow

User types `foo.eth` → `BrowserURL.parse` detects bare `.eth` → `BrowserTab.navigate(.ens(name))` → resolver runs in a cancelable Task while the UI shows "Resolving foo.eth…" → on success, the bzz URL loads in the webview and the shield appears; on unverified-with-setting-on, the interstitial replaces the webview area; on conflict/anchorDisagreement, a red interstitial with no bypass. The address bar stays on `ens://foo.eth` so revisits re-resolve and pick up any content-hash rotation. Favicons key on the ens name, not the bzz hash, so they survive rotation.

Back/Forward onto an ENS-backed entry (`bzz://`, `ipfs://`, `ipns://` or `ens://` with a `.eth` host) keeps WebKit's history traversal but never restores the verdict from the first visit (desktop #86): `BrowserTab.reverifyTrust` clears the shield, re-runs `resolveContent` under the current settings (the resolver cache applies — not a hard reload) and applies the fresh result — shield updated in place, the unverified interstitial over the restored page when "Block unverified" is on ("Continue once" keeps the page without pushing a duplicate entry), the red conflict / anchor-disagreement gate, or no verdict at all when resolution fails. The history stack is never changed.

Input that is not a URL, hash, name or hostname (`BrowserURL.parse` returns nil) is a web search (desktop parity): `SearchEngine.buildURL` sends it to the engine chosen under Settings → Search — DuckDuckGo by default, or Google, Bing, Brave Search, Ecosia, Startpage, or a custom HTTPS template with one `{searchTerms}` / `%s` placeholder (`SearchEngine.normalizeTemplate` refuses anything else; an invalid custom engine or a stale id falls back to the default).

**Site permissions** (desktop parity, scoped to WKWebView's host hooks): camera and microphone (`requestMediaCapturePermissionFor`) and motion/orientation (`requestDeviceOrientationAndMotionPermissionFor`) go through `BrowserTab.requestSitePermission`. `SitePermissionStore.shared` answers from remembered decisions (persisted per `scheme://host[:port]`, so an ENS host keeps its decisions across content-hash rotation) or a run-scoped embargo; otherwise the request is parked on the tab (`pendingPermissionRequest`, one at a time, queued) and `SitePermissionPrompt` asks Allow / Block with "Remember for this site". Swiping the prompt away denies once without recording; the third dismissal in a row for the same site + permission blocks it for the rest of the run (desktop #364). A navigation withdraws the departing page's prompts. Settings → Site Permissions lists remembered decisions and embargoes per site with per-row removal and Remove all. From the page (2026-10-02, desktop indicator parity): a site with remembered or embargoed decisions shows a `hand.raised` indicator in the address bar's leading slot (`SitePermissionIndicator` → `SitePermissionsSheet`, swipe to Remove, Remove all for this site); when a trust shield occupies that slot the same rows appear as "Permissions for this site" in the shield's sheet. Both read `BrowserTab.permissionContext` — the page origin plus the tab's own store, so a private tab lists and lifts only its ephemeral decisions. Location stays WebKit's own prompt (no host hook; since 2026-10-04 the app ships `NSLocationWhenInUseUsageDescription` so that prompt can appear at all — without it every `navigator.geolocation` call failed; the "always" location keys are deliberately absent, the default-browser entitlement forbids them); notifications, clipboard-read and MIDI are not supported in WKWebView.

**Radicle identity from the recovery phrase** (2026-10-03, desktop parity): see `docs/radicle-ios.md` § Identity — `RadicleIdentityKey` (SLIP-0010 `m/44'/73404'/0'/0'/0'`), `RadicleIdentityStore` (Keychain, device-only), `RadicleRuntime.start` (libradicle `start_with_key`, in memory), `RadicleIdentityCoordinator.checkAndHeal` on vault/node changes.

**Links from other apps and the default-browser role** (2026-10-03, desktop "open links and shared text from other apps; default browser"): `Info.plist` registers `http`, `https`, `bzz`, `ipfs`, `ipns`, `ens`, `web3` and `rad` next to the app's own `freedom` scheme; `IncomingLink.classify` sorts a URL handed to the app into the OpenLV pairing link, a page (`BrowserURL.classify` / `parse`, only on the browser's own schemes so `mailto:` is never read as a hostname), an `ethereum:` payment (the Send form, via `TabStore.pendingEthereumURI`) or not ours; `FreedomApp.onOpenURL` starts the pairing session or calls `TabStore.openFromOutside`, which opens a new non-private tab, navigates it and bumps `externalOpenToken` so `TabsRoot` presents the page over the overview. `Freedom.entitlements` carries `com.apple.developer.web-browser` (the role behind Settings → Default Apps → Browser; About has a "Make Freedom the default browser" row that opens that screen on iOS 18.3+). **The entitlement is managed by Apple**: Apple granted it for `com.browser.Freedom` on 2026-12-15, so the entitlements file now applies to every build. A device build signs only while the App ID has the "Default Web Browser" capability switched on (Certificates, Identifiers & Profiles → the App ID → Additional Capabilities); until 2026-12-15 the file was limited to simulator builds (`CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*]`) for that reason. The same entitlement is what lets WKWebView run WebAuthn, so passkeys work through Apple's own passkey sheet with no app code. A share extension (shared text from other apps) is not part of this; it needs a second target.

**Friendly error pages for web loads** (2026-10-02, desktop parity): `didFailProvisionalNavigation` / `didFail` hand the error to `BrowserTab.presentLoadFailure`, which classifies it (`WebErrorPage.kind`: offline, host not found, can't connect, timed out, certificate with the reason, client certificate, ATS-blocked, generic; WebKit cancels and frame-load interruptions show nothing) and loads the rendered page with `loadSimulatedRequest` for the failed URL — so the address bar keeps the URL, back/forward hold the real entry, history records no visit, and reload (`errorPageURL`) retries the request through the normal pipeline. Certificate errors are never bypassed. A name that fails to resolve (`resolveAndLoad`) or an onchain app whose code cannot be fetched gets the same page (`.notResolved`) for its pseudo URL (`ens://name`, `web3://…`), so the red address-bar banner is gone for those and reload re-resolves; the banner remains only for failures without a page. The dweb handlers keep serving their own `SchemeHandlerErrorPage`.

**Settings search** (2026-10-02, desktop parity): a search field on the settings hub; a non-empty query replaces the rows with every matching control grouped by section, and a tap opens the control's page (`path = entry.path`; the query stays so Back returns to the results). `SettingsSearchIndex` is curated per page — label, helper line, section, destination path, keywords — because SwiftUI views can't be introspected; chains are added from `ChainStore` at search time. Case-insensitive substring, no fuzzy matching. Add an entry whenever a settings control is added; `SettingsSearchTests` checks ids and paths. `FREEDOM_DEBUG_SETTINGS=find:<query>` opens the hub with that query.

**About and licences** (2026-10-02, desktop `NOTICES` parity): Settings → About shows the version, the source link, the four native components with their versions, and "Open-source licences" — a searchable list of every bundled component (components, filter lists, Swift packages, Rust crates linked into FreedomMobile) with a page per entry carrying its licence texts and any Apache NOTICE. The inventory is `Resources/licenses.json`, generated by `scripts/licenses/generate.py` from Package.resolved + the DerivedData checkouts, the aggregator's `cargo metadata` at the pinned tag, the ad-block `metadata.json`, and GitHub/SPDX for the texts; `LicensesTests` fails when it drifts from the FreedomMobile pin or the Swift package set, so regenerate after every bump.

**External app links** (desktop parity): a navigation or popup whose scheme the browser does not handle (`ExternalLinks.isExternal` — anything but http(s), the dweb schemes, `freedom`, and WebKit's own about/blob/data/javascript/file) is cancelled and becomes a site-permission request of kind `.externalApps` for the page's origin ("example.com wants to open Mail", the target named from the scheme). Allow hands the URL to the system (`UIApplication.open`); remembered decisions and the dismissal embargo apply like the other permissions, and Settings → Site Permissions lists "Open other apps" per site.

**Downloads** (desktop "Download Manager" parity): a main-frame response the web view cannot render, or one served as an attachment, and any `<a download>` navigation become a `WKDownload` (`BrowserTab.shouldDownload`, `shouldPerformDownload`) — http(s), the dweb scheme handlers and data URIs alike. `DownloadManager.shared` is the `WKDownloadDelegate`: files land in Documents/Downloads under a collision-free name, progress comes from the download's `Progress`, pause is a cancel that keeps WebKit's resume data and resume goes through the originating web view (or any live tab), an interrupted download from a previous run is a failure. The index next to the files persists history. The downloads page (menu → Downloads) offers pause / resume / cancel / open (Quick Look) / share (incl. Save to Files) / remove and Clear All; `DownloadShelf` sits above the bottom chrome while a download runs and for a few seconds after one completes. Files are never opened automatically.

**Find in page** (Safari's flow, desktop's Cmd+F bar): while the address bar is edited, the typed text is also searched in the page (`FindInPage.countScript`, debounced 150 ms, case-insensitive over `innerText`) and an "On This Page" row under the history suggestions shows the count. Tapping it leaves edit mode and hands the term to UIKit's find navigator (`isFindInteractionEnabled`, `searchText` + `presentFindNavigator` + `findNext`): first match highlighted, next / previous, Done. While the navigator is visible (`BrowserTab.isFinding`, polled from `isFindNavigatorVisible` since UIKit gives the host no Done callback) the bottom chrome steps aside so the navigator sits where the address bar was; Done or a navigation brings it back. No menu entry.

**Context menus** (desktop's link / image / selection menus): long-press on a link shows a preview of the target (`LinkPreviewController`, a web view from the tab's configuration so dweb schemes preview too) with Open in New Tab, Open in Background, Copy Link, Share, and — when the link wraps an image — Open Image in New Tab, Copy Image Address, Save Image (web URLs only; Photos add permission). Tapping the preview opens the link in this tab through `navigate(to:)`, gates included. WebKit only hands the host the link URL, so a user script records the element under the last touch (`window.__freedomTouch`) and relays the current selection to the tab; `FreedomWebView.buildMenu` adds "Search <Engine> for “…”" (selection elided at 32, desktop parity) to the selection edit menu, opening the results in a new tab. `TabStore.open(_:inBackground:from:)` places a background tab right after its opener. Not covered: a long-press on a bare image (WebKit offers the host no hook without a link).

**Private tabs** (desktop's private windows, per tab): `TabRecord.isPrivate`. The web view runs on a `nonPersistent()` data store — cookies, logins, caches and site data evaporate with the tab; a popup or context-menu tab opened from a private tab is private too. No local traces: no history entry, no favicon fetch, excluded from address-bar suggestions; downloads are tracked in memory only (`DownloadItem.ephemeral`, gone at the next launch, the file stays); site-permission decisions go to an in-memory `SitePermissionStore(ephemeral:)` that dies with the tab and never touches the profile store. Identity and wallet are persistent by design, so a private tab gets no page-facing providers (no `window.ethereum` / `window.swarm` / `window.radicle`, nothing announces); the wallet UI itself stays reachable. Private records are deleted at the next launch (`reloadRecords`). Chrome: an eye-slash glyph in the pill and a purple badge on the switcher card; menu → New private tab. The tab overview shows one group at a time — Safari's bottom bar: + (a tab in the shown group), a Private / N Tabs switch, Done — and opens on the active tab's group.

**Swarm permission manifests** (desktop's `permission-manifests.js`; spec in [swarm-permission-manifests.md](swarm-permission-manifests.md)): a `bzz://` app can ship `freedom-manifest.json` at its root declaring the capabilities it needs (`publish`, `feeds`, `signing`, `messaging`, each with a one-line `why`). `SwarmBridge` runs `SwarmManifestStore.check` before every grant-touching `window.swarm` method — discovery only on `swarm_requestAccess`, refresh on the rest — once per page load and origin. New or changed declarations park a `.swarmManifest` approval; `SwarmManifestSheet` shows browser labels plus the app's reasons and settles the short-lived token itself: *Allow all* projects the declaration onto the ordinary stores (connection, app-scoped feed identity, auto-approve flags, messaging grant), *Connect, but ask each time* connects and leaves the per-action prompts, *Don't allow* rejects (a rejected first contact leaves no record; the rejection is cached for the page). The record tracks which capability owns which projection, so a capability the app stops declaring withdraws only what it turned on, a grant the user made by hand is never taken away, and a hand-made change detaches manifest ownership (`SwarmMutationSource`). An absent or invalid manifest for a known app prunes its managed grants; a transient failure keeps them and backs off. Records live in `swarm-manifest-grants.json` (desktop's layout). Settings → Swarm → App permissions lists them with *Ask each time* and *Disconnect*.

**Publish on Swarm** (desktop's `freedom://publish` page): Nodes → Swarm node → *Publish on Swarm* (shown once publishing setup is complete) publishes a file (Files picker, name and MIME type kept), a folder (every regular file as a USTAR collection, `index.html` auto-detected as the index document, `.DS_Store` skipped, 100-byte path limit) or typed text through the node. `SwarmUserPublisher` prepares the payload, picks the best stamp, records a `SwarmPublishHistoryRecord` under the `freedom://publish` origin (desktop's `USER_ORIGIN`), uploads via `SwarmPublishService`, then follows bee's tag (`sent / split`, 2 s poll, 10 min cap) before showing the `bzz://` URL with Copy URL / Copy reference / Open (a new tab; the `dismissNodesUI` environment closure closes the drawer or sheet) and the three most recent publishes. Payloads are held in memory, so a 100 MB cap applies. Without a usable stamp the actions are disabled behind a banner that links to the stamps page.

**Myotis per-network switches** (2026-10-02, desktop parity): under the master "Enable", Ethereum and Gnosis each have a switch (`SettingsStore.myotisMainnetEnabled` / `myotisGnosisEnabled`, both default on; `isMyotisEnabled(chainID:)` is what the resolver and chain-source badges read). `MyotisNode.startChain` boots one engine beside the running ones, `stopChain` tears one down and forgets its state (the last one is a full stop); the app's launch path starts `settings.myotisEnabledNetworks`. A `stop()` that races a new `start()` no longer clobbers the status (generation check on the detached completion).

**Ant chain transport** (desktop PR #419 over ant's FFI callback; [ant-chain-bridge.md](ant-chain-bridge.md)): the embedded Swarm node's Gnosis reads and broadcasts no longer go to one pinned RPC. `SwarmNode.chainTransport` is installed with `ant_set_chain_transport` right after `ant_init`; `AntChainBridge` answers ant's eight JSON-RPC methods from the chain-data router — reads under Gnosis's read policy as background work (`Options.background`: Myotis only when idle, never queued), `eth_sendRawTransaction` only for a signed chain-100 transaction under the broadcast policy. Exhausted sources are JSON-RPC errors, never `-32000` (ant's "replay against the pinned URL" signal). `eth_getLogs` failures are ranked (`Options.rankError`, `ErrorKeeper`) so ant halves its scan window on a real range limit and not on a throttle. With the transport in place the node also runs `ant_storage_discover` after start (antd's startup batch rediscovery).

**Transaction history** (desktop's payment history for the kinds iOS signs): `WalletTransactionRecord` (SwiftData) is appended by `TransactionService.send` the moment a broadcast returns a hash — the wallet's Send flow passes the recipient / token / amount it showed, the dapp bridge describes an `eth_sendTransaction` as the transfer the user sees (`ERC20Coder.decodeTransfer` for `transfer(to, amount)`, native otherwise) with the dapp's permission key as origin. `WalletTransactionHistoryStore.track` follows `eth_getTransactionReceipt` at the chain's block cadence for up to ten minutes (`0x1` confirmed, `0x0` failed with "Reverted on chain", gas used and effective price kept); a row still pending at launch gets one receipt lookup (`repollPending`, desktop's namesake). Writes are best-effort and never fail a send. Wallet → **Activity** lists rows newest first with a status badge and a pending count on the home row; the detail view shows from / to / origin / chain / fee, opens the explorer in a new tab, copies the hash, and can remove the row.

**Tezos Domains** (`.tez`, desktop's native Tezos Domains website resolution; [tezos-domains.md](tezos-domains.md)): `ContentNameResolver` fronts every name the browser resolves — `.tez` to `TezosDomainsResolver`, the rest to `ENSResolver` — and conforms to `ENSResolving`, so the tab, both content scheme handlers, the favicon store and the manifest fetcher take it unchanged. The resolver reads the mainnet registry through three public Tezos RPC endpoints pinned to one anchor block (min head − 8, median outlier rejection, strict-majority rules for heads, anchors and answers), discovers the registry's big maps from the proxy script, hashes the name with BLAKE2b-256 + base58check (`Tezos/Blake2b.swift`), honours expiry and `td:ttl`, and yields an `ENSTrust` with `system: .tezos`. `web:redirect_url` wins over `web:content_url`; HTTP(S) records navigate directly, IPFS / IPNS records are served under the name (`ipfs://name.tez/…`, origin stays the name, `IpfsSchemeHandler` prepends the record's base path). Records pointing at another dweb name are refused. `BrowserURL.tez` covers bare `name.tez`, `tez://` (display form) and content / http URLs with a `.tez` host; `OriginIdentity` keys `.tez` names bare; conflicts reuse the ENS interstitial with human-readable group values.

**Reopen closed tab** (desktop Cmd+Shift+T): `RecentlyClosedTabs` is a bounded, most-recent-first list of what was closed this run (one per URL; private and empty tabs excluded; not persisted). It lives where Safari hides it: a long press on the tab overview's + lists the entries, a tap reopens one as a new tab in the front. No menu entry.

**Tab overview as the base layer** (Safari's model): `TabsRoot` is the window's root — the overview (`TabSwitcher`) is always there, and the browsing surface (`ContentView`) is a `fullScreenCover` on top of it with `navigationTransition(.zoom(sourceID: activeRecordID))`; every card's thumbnail is a `matchedTransitionSource`. Revealing the overview is a dismissal: `TabsRoot.showTabs` snapshots the active tab first (so the card already shows the page), then the page shrinks into its card; picking a card, tapping + or Done presents the page growing out of the active card, and the transition's pinch / drag-down to leave a page comes for free. The overview lands on the active tab's group and card on every reveal (`revealToken`). Launch presents the page without a visible transition; `FREEDOM_DEBUG_SHOW=tabs` (DEBUG) starts on the overview. Consequence of the inversion: `ContentView` is recreated on every trip through the overview (its `@State` — edit mode, banners — resets; long-lived work stays on the root's `.task`s in `FreedomApp`), and its sheets present from the page layer.

### Tests

61 tests across 7 test files. Every security invariant has coverage: median-vs-outlier, plurality-below-majority-even-at-user-M, NO_RESOLVER-vs-NO_CONTENTHASH bucket isolation, M-agreement early-resolve, second-wave escalation, cache-hit-skips-consensus, in-flight dedup. UI layers (shield, interstitials) aren't unit-tested — they're tested on-device.

### Deferred

- **CCIP-Read** for `.box` / 3DNS names (web3.swift has `OffchainLookup`; wiring pending).
- **Reverse resolution** (`addr` → `name`) — lands with the wallet.
- **Public `invalidate()`** on `ENSResolver` — currently can't clear the resolution cache from outside; lands with settings UI when user edits can trigger it.
- **Settings UI** — the 10 keys are persisted and respected, but there's no screen to edit them. Defaults work; advanced users need code-level access.
- **Speculative gateway prefetch** — latency optimization, not a trust property.

---

## 13. Key commits (updated)

### M3 — browser UI

- `43b4c26` — M3.1: single-tab chrome
- `1b581d1` — M3.2: multi-tab with persistence
- `444ae52` — M3.3: browsing history
- `efc1727` — M3.4: bookmarks
- `4f9bf4a` — M3.5: home page
- `c781bd6` — M3.6: history polish
- `bf3f830` — M3.7: favicons

### M4 — ENS resolution

- `d35ad84` — M4.1: scaffold + web3.swift dependency
- `fc3c18f` — M4.2: SettingsStore mirroring desktop
- `c281548` — M4.3: RPC pool with quarantine
- `5701227` — M4.4: single-leg UR.resolve primitive
- `731acc3` — M4.4.5: test target + first coverage
- `68fa859` — M4.5: anchor corroboration
- `c0f8986` — M4.6: quorum wave + orchestrator
- `54d5329` — M4.7: resolveContent (normalize, decode, cache, dedup)
- `0e315da` — M4.8: navigation integration (first demoable)
- `91d0cc0` — M4.10: trust shield
- `b88a496` — M4.11: interstitials

**`.gitignore`**. `build/` is ignored in `bee-lite-java/`. `Mobile.xcframework/` and `xcuserdata/`, `.swiftpm/`, `DerivedData/` are ignored in `swarm-mobile-ios/`. None of these should ever be committed.
