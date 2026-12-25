# Freedom Browser — iOS

A native iOS browser for websites hosted on the [Swarm](https://ethswarm.org) and [IPFS](https://ipfs.tech) decentralized storage networks. Every page is retrieved peer-to-peer over libp2p/QUIC by full nodes embedded inside the app — no HTTP gateway, no remote proxy.

> **Status: pre-alpha.** Internal TestFlight distribution is live. Loads Swarm- and IPFS-hosted SPAs and resolves ENS names end-to-end on simulator and device, with per-site origin isolation, multi-tab browsing, history/bookmarks, and vault-derived node identities matching desktop Freedom. Missing before a public beta: background-execution strategy, external TestFlight (privacy policy + Beta App Review), custom error pages. See [docs/architecture.md](docs/architecture.md) and [docs/ens-resolution.md](docs/ens-resolution.md) for the full picture and roadmap.

## How it works

```
Freedom (iOS app, SwiftUI)
       │ import SwarmKit / IPFSKit
       ▼
Packages/SwarmKit (one Swift package, two library products)
       │ shared .binaryTarget (URL + SHA256)
       ▼
freedom-node-mobile → Mobile.xcframework
       (single Go runtime, embeds both bee + kubo)
```

A single combined `Mobile.xcframework` is required because two separately-bound gomobile xcframeworks cannot coexist in one iOS process — each Go runtime tries to claim the same TLS slot at module init and crashes the second one. Kubo and bee live inside one Go binary, sharing one runtime, with the iOS-side `SwarmKit` and `IPFSKit` packages exposing each node's surface independently.

1. On launch the app starts both nodes in parallel — bee (Swarm) on `:1633`, kubo (IPFS) on `:5050`.
2. The Swarm node finds its first peers itself. IPFS uses kubo's autoclient routing (delegated routing + a light DHT client) by default — configurable in Settings.
3. Three custom `WKURLSchemeHandler`s — `bzz://`, `ipfs://`, `ipns://` — translate every WKWebView request into a call on the respective local HTTP gateway, so relative asset paths, sub-page links, and dynamic `fetch()` calls all resolve correctly.
4. Origin isolation is preserved per scheme: `bzz://<siteHash>/`, `ipfs://<cid>/`, and `ipns://<name>/` are each their own page origin; cookies, `localStorage`, and service workers stay scoped per site.
5. Typing an ENS name (bare `vitalik.eth`, `ens://foo.eth`, or `https://foo.eth`) is resolved by [freedom-core](https://github.com/solardev-xyz/freedom-core), as in the desktop browser: with a proof from the embedded light client, or by an **M-of-K consensus** of public Ethereum RPCs at a corroborated block hash. The decoded EIP-1577 contenthash routes to `bzz://`, `ipfs://`, or `ipns://` depending on the codec; disagreements surface an interstitial rather than silently loading attacker-selected content. See [docs/ens-resolution.md](docs/ens-resolution.md).
6. The wallet's keys, and with them the identities of the Swarm and Radicle nodes, are derived from the recovery phrase by [freedom-core](https://github.com/solardev-xyz/freedom-core), as on desktop. The same phrase gives the same identities on both. No private key or phrase reaches the app's own code, except to be shown or typed. See [docs/freedom-core-migration.md § 15](docs/freedom-core-migration.md#15-what-was-built).

## Building

Clone, open in Xcode, build. `Mobile.xcframework` (the combined bee + kubo node) is fetched automatically by SPM from a pinned, SHA256-verified GitHub Release — no cross-repo checkout needed.

```bash
git clone git@github.com:solardev-xyz/freedom-browser-ios.git
cd freedom-browser-ios/Freedom
open Freedom.xcodeproj
# ⌘R
```

On first resolve, SPM downloads `Mobile.xcframework.zip` (~171 MB zipped, 533 MB unzipped) from [solardev-xyz/freedom-node-mobile releases](https://github.com/solardev-xyz/freedom-node-mobile/releases) and caches it per toolchain. Subsequent builds reuse the cached artifact.

**Rebuilding the xcframework** is only needed if you're touching the Go code in [solardev-xyz/freedom-node-mobile](https://github.com/solardev-xyz/freedom-node-mobile) (branch `ios-build-target`). See [docs/architecture.md § 6](docs/architecture.md) for the gomobile pipeline + release-cut steps.

## Docs

- [**architecture.md**](docs/architecture.md) — full end-to-end picture: repo layout, gomobile build pipeline, the gotchas we hit, SwarmKit / IPFSKit design, productization roadmap, operating notes.
- [**ens-resolution.md**](docs/ens-resolution.md) — name resolution: threat model, what freedom-core does and what the app does, trust levels, settings.
- [**freedom-core-migration.md**](docs/freedom-core-migration.md) — how freedom-core became the app's wallet, signer and judge of what sites may do, and what the app does around it.

## Status of embedded features

| | Works on Simulator | Works on device |
|---|---|---|
| Bee node start in ultra-light mode | ✅ | ✅ |
| Kubo node start in lowpower + autoclient mode | ✅ | ? |
| Connect to Swarm peers | ✅ | ✅ |
| Connect to IPFS peers | ✅ | ? |
| Load a Swarm-hosted SPA | ✅ | ✅ |
| Load an IPFS-hosted CID / IPNS name | ✅ | ? |
| Relative `/bzz/<ref>/` and `/ipfs/<cid>/` dynamic fetches | ✅ | ? |
| Per-site origin isolation (per scheme) | ✅ | ✅ |
| ENS resolution → bzz contenthash | ✅ | ✅ |
| ENS resolution → ipfs / ipns contenthash (EIP-1577 spec-grounded) | ✅ | ? |
| CCIP-Read (EIP-3668) offchain resolvers | ✅ (setting OFF by default) | ✅ (setting OFF by default) |
| Multi-tab browsing, history, bookmarks, favicons | ✅ | ✅ |
| Swarm and Radicle identities from the recovery phrase | ✅ | ? |
| Emoji rendering | ⚠️ simulator font gap | ✅ |

## License

TBD.
