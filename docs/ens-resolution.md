# Name resolution

How the app turns `vitalik.eth`, `ens://foo.eth`, a wallet recipient or a `.wei` / `.gwei` / `.tez` name into what it leads to, without letting a single lying RPC server redirect the user.

**[freedom-core](https://github.com/solardev-xyz/freedom-core) does the resolving**, with the same code as the desktop browser: normalization, the Universal Resolver, quorum, CCIP-Read, caches, server quarantine and Tezos Domains. Its design document 0004 is the reference for all of that. This page is about what stays in the app: telling the core what to use, fetching what it asks for, and showing what it says.

## Threat model

A user types `foo.eth`. Without cross-checking, we'd ask one public Ethereum RPC "what contenthash does `foo.eth` resolve to?", trust the answer, and load whatever `bzz://<hash>` it names. A single compromised or malicious public RPC in the default list could silently redirect any ENS name to attacker-chosen content. **We prevent this by asking the embedded light client for a proof, or by requiring M-of-K public RPCs to return byte-identical Universal Resolver responses at a shared, corroborated block hash.** K=3, M=2 by default, configurable. In-scope: one lying RPC, flaky/timing-out RPCs, stale or forged block anchors. Out of scope: attacker-majority of the provider pool (K-of-M breaks structurally in that case — user must add their own provider or run a node). Users who configure their own RPC opt into single-source trust explicitly; users on the default pool get the quorum treatment.

## Pipeline

```
NameResolver.resolveName / resolveAddress / reverseResolve      ENSResolving, for tabs, scheme handlers, wallet
 → CoreNaming.lookup                                            tells the core what has changed, then asks it
     → CoreRuntime.run                                          opens the engine the first time
     → naming.configure, naming.availability                    only what the core doesn't know yet
     → naming.resolve_content / _address / _reverse / _tezos
          ← shell.rpc, shell.tezos     CoreHTTP                 one exchange with a configured server
          ← shell.gateway              CoreGateway              one exchange with a CCIP-Read gateway
          ← shell.verified             MyotisNode               one proven eth_call
 → ENSResolvedContent / ResolvedAddress / AddressName          or an ENSResolutionError
```

- **Order.** The core walks the user's methods: Myotis (when it can serve), RPC quorum, Direct RPC. A method's own failure falls through to the next; a definite answer (data, a proven "nothing there", a conflict) ends the walk. Colibri answers no names. It stays a source for chain data (`docs/chain-data-router.md`).
- **Quorum.** At least three *providers* are needed, not three addresses: two endpoints of one provider count once (`CoreEndpoints.providers`). With fewer, one server answers and the result is unverified.
- **Myotis** has 5 s in a lookup, then the next method is asked. Its call can't be cancelled, so at most eight run at once.
- **A change overtakes an answer.** Each configuration, and each time the light client comes or goes, raises a counter in the core. An answer from before the last change is asked for again, three times at most. Work the core asked for before the change isn't started any more (`CoreEndpoints.isCurrent`).
- **Caches** are the core's. `NameResolver.invalidate()` (Done in Settings) has it forget names and quarantined servers.
- A lookup ends after 120 s whatever happens, with starting the engine and telling it of changes included.

## What the app must do right

- **Servers are named by references.** The core gets `CoreEndpoints.reference(to:)`, a keyed hash that changes with every run of the engine, not the URL, which may hold an API key. A reference is only turned back into a URL while the current settings contain that server for that purpose.
- **`CoreHTTP`** sends no cookies or credentials and keeps no cache. A redirect is followed on the same host only, never from https to http; for Tezos, none is. An answer is at most 720 KiB. Those that wait to be written into a reply have 64 MiB together, and the replies that wait to be sent have a limit of their own in `CoreSession`. Cancelling closes the connection.
- **`CoreGateway`** (in `CoreKit`) asks the URLs a *contract* names, so it goes through the Rust gateway client: https only, no redirects, and no address in the local network, even if DNS leads there. With CCIP-Read switched off none is asked, and a lookup that needs one fails with `.ccipDisabled`. Where servers all fail, or the only one does, the core doesn't always say why, and the error names the switch as a possible reason. Turning the switch has the core forget what it knew.
- **`Proven`** passes on a result with the number of the block it was read at, or a revert's bytes. A malformed revert is a failure of the light client, not a name without a record.
- **A page and its shield rest on one answer** (`PageName`). The tab looks the name up, and the scheme handlers take the answer from the tab for the page and all it loads under its own name. A script that sends the tab to another name goes through the tab as well.
- **There can be two pages:** the one that is shown and the one on its way, or behind a gate. Each has its own answer. The shown page goes on loading from its own. The shield says nothing while another one is on its way, since the address bar already has that one's address, and comes with the new page, or back if that never comes.
- **Back and Forward look the name up again.** WebKit may bring a page back as it was left, so the tab keeps what each page in its history was made of. The shield says something only once that and the new answer agree. If the name leads to other content, the page is loaded again, once. If it is published in another way now (`ipfs` instead of `bzz`), the tab asks, as it does for a typed `bzz://` address. What the user asked for since then goes first. "Go back" on such a page returns to the one they left for it.
- **What the user asked for, a page can't replace.** From then until its first bytes, and while they are asked something, the page that is still shown goes nowhere by itself: not to another name or page, not Back or Forward, and not by reloading (`BrowserTab.refuses`). A link they tap on and a swipe count as theirs, but only if they have touched the page since, or VoiceOver or Switch Control is on, which touch nothing. A link to a place in the page they are on means that they stay there. Where WebKit gives up the tab's own load for what the page wanted, the tab starts it again (`resume`), three times at most: then the page has its way.
  - **A redirect looks the same.** WebKit doesn't say what is one. From iOS 26.3 on, its address tells it from what the page wants. On older versions, a page can take the place of a web address that loads slowly, as it can in Safari.
  - **"Go back"** at a question returns to the page the user came from. If that page has meanwhile pushed addresses of its own and its place in the list is gone, it is loaded afresh.
- **Events go to the page that is shown.** What the wallet, Swarm and Radicle tell a page by themselves (another account or network, for instance) is matched against the document WebKit has committed (`BridgePageGate.listener`), not against the name that is being looked up.
- **A typed place in the page** (`foo.eth/#chapter`) makes WebKit scroll instead of load, where all before the `#` is written alike. If the name leads to other content by now, the page is loaded again.
- **A Tezos name's website may be another name.** One that leads back to a name on the way ends with an error page.
- **Pages load at their name** (`ipfs://vitalik.eth`, `bzz://foo.eth`), not at the hash, so their storage and permissions outlast a new version of the site. The exception is an IPNS record on a DNS name, which loads by its key, as `ipns://example.com` already means DNSLink. The tab remembers which name led to a key, and a refresh asks the name again.

## Trust

`ENSTrust` carries the level, the method, the block and the servers.

| Level | From |
| --- | --- |
| `verified` | a Myotis proof, or M of K providers that agree |
| `userConfigured` | the user's own server (Direct RPC) |
| `unverified` | one public server |
| `conflict` | providers that disagree |

A Myotis answer is at the *optimistic* head: attested by the sync committee, not final yet. The trust sheet says so.

In the wallet (`AddressName`, `AddressNameLabel`) the green seal is for a verified answer only. A name from the user's own server has a blue shield, one from a single public server an orange mark, and a name an address merely claims an orange warning.

## Settings

| Key | Default | Purpose |
| --- | --- | --- |
| `ensResolutionOrder` | `myotis, quorum, user-configured` | Every method once, in order |
| `ensResolutionEnabled` | `myotis, quorum` | Which of them run; Direct RPC is off by default |
| `ensPreferVerified` | true | Hold an unverified answer while later methods try to verify |
| `ensRpcUrl` | "" | Direct RPC's server; empty means the first public one. One that isn't a URL is never replaced by a public one |
| `ensQuorumK`, `ensQuorumM` | 3, 2 | Providers asked, and how many must agree. Also Ethereum's chain policy |
| `ensQuorumTimeoutMs` | 5000 | Per server. Also Ethereum's chain policy |
| `ensBlockAnchor` | `latest` | `latest` / `latest-32` / `finalized` |
| `ensBlockAnchorTtlMs` | 30000 | How long the quorum's block is reused |
| `blockUnverifiedEns` | true | Route unverified outcomes through the interstitial |
| `enableCcipRead` | true | Ask the gateways a resolver names (EIP-3668) |

The servers are those of Ethereum under Settings → Chains.

**Saved orders with Colibri** are changed once, as on desktop: to Myotis and the RPC quorum if Myotis was on, else to the quorum alone. The earlier migration from the single method picker still runs before that.

## Which names

`NameSystem.isPotentialEnsName`: any dot-separated string without whitespace, `/ : @ ? # % \` or control characters and no empty label. It applies where the user asked for a name: the wallet's recipient field, `ens://`, and `bzz://` / `ipfs://` hosts (`URL.ensName`). Bare DNS in the address bar stays https; `ipns://<dns>` stays DNSLink; `NameSystem.isKnownIpfsGatewayHost` keeps `ipfs://ipfs.io/ipfs/<cid>` out. Whether a name is valid is the core's decision (ENSIP-15).

An address is the network's own record, the record for every EVM network, or the Ethereum address. The Send screen says so when it is the last (`ResolvedAddress.isEthereumFallback`). WNS and GNS have addresses on Ethereum only.

`.tez` names: see [tezos-domains.md](tezos-domains.md).

## What the user sees

- **Address bar input**: `BrowserURL.parse` detects bare `name.eth`, `ens://<any candidate>` literal, and `https://name.eth` (no DNS `.eth` TLD exists, so routing to ENS is unambiguous). Bare Unicode names with a path tail (`🦇.eth/blog`) are parsed by hand rather than through `URL`.
- **Resolve banner**: "Resolving `name.eth`…" above the progress bar while the consensus pass is in flight.
- **Trust shield** (`TrustShield.swift`): small colored shield icon to the left of the address-bar text field, bound to `tab.currentTrust`. Tap opens a sheet listing agreed / dissented / silent providers + the pinned block.
- **Interstitials** (`ENSInterstitial.swift`): replace the webview area (not overlay) when `tab.pendingGate` is set. They and the address bar name the site they are about (`addressURL`). The page behind stays as it is, and so does `displayURL`: the wallet and the other providers act for that. Reload asks again about what the question was about.
  - `.unverifiedUntrusted` — amber. "Continue once" + "Go back". One-shot bypass, not remembered.
  - `.conflict` — red. Lists each `ENSConflictGroup` with its hosts + a short hex preview of the disputed bytes. "Go back" only.
  - `.anchorDisagreement` — red. Shows bucket/threshold counts. "Go back" only.
  - `.codecMismatch` — amber (2026-10-02, desktop "typed scheme is an assertion"). `bzz://name.eth`, `ipfs://name.eth` or `ipns://name.eth` typed, clicked, restored or reloaded carries the scheme as `BrowserURL.ens(codec:)`; a resolution on another codec gates with "Resolves to X, not Y" instead of silently switching transports. "Open on X://" re-navigates without the assertion; "Go back". Bare names, `ens://` and `https://` assert nothing. The scheme handlers keep enforcing the same rule for subresource fetches (`SchemeHandlerErrorPage.codecMismatch`).

**History and bookmarks store the `ens://name.eth` form**, not the resolved `bzz://<hash>`. Revisits re-resolve and pick up any content-hash rotation by the ENS record owner. Favicons key on the same form, so a cached favicon survives rotation.

## Files

```
Freedom/Freedom/Core/
├── NameResolver.swift    the app's settings in, the app's types out
├── NamingAnswers.swift   the core's answers, and ENSTrust from them
├── CoreNaming.swift      configuration, availability, asking again
├── CoreTelling.swift     telling the core of changes, one at a time
├── CoreRuntime.swift     one engine; three starts a minute at most
├── CoreShell.swift       what the core asks for
├── CoreHTTP.swift        exchanges with configured servers
└── CoreEndpoints.swift   references, and which servers are one provider
Freedom/Freedom/
├── NameSystem.swift      which strings are names
├── PageName.swift        one answer for a page, what it loads and its shield
├── ENSResolving.swift    the protocol, and what consumers get
├── ENSResult.swift       content, errors, conflict groups
├── ENSTrust.swift        levels, methods, block
├── TrustShield.swift     shield and sheet
└── ENSInterstitial.swift gates
Packages/SwarmKit/Sources/CoreKit/   the engine's Swift client, and CoreGateway
```

## Tests

- `NamingReplayTests` plays the lookups recorded for freedom-core (`Vectors/naming-replay.json`, an exact copy of `vectors/naming-replay.json` there) through the app and the real engine: the settings go in, the recorded servers, gateways and light client answer, and what the app shows is compared. Longer scenarios and those with special limits are the core's own. The few whose outcome differs on purpose are listed in the test.
- `NameResolverTests`: settings no recording has, such as only an own server, one provider, or none.
- `CoreAdaptersTests`: servers, HTTP rules, gateways, proofs, restarts.
- `PageNameTests`, `NamedPageTabTests`: one answer per page, in a real tab, with names that lead elsewhere each time.
- `ENSResolutionOrderTests`, `ENSNameCandidateTests`, `TezosDomainsTests`, `NameSystemTests`: settings and names.
- `ENSv2ReadinessLiveTests`: the [ENSv2 readiness guide](https://docs.ens.domains/web/ensv2-readiness/)'s names on the real network, opt-in (`docs/audits/ensv2-readiness.md`).
