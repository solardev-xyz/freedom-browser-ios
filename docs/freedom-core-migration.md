# Moving the iOS app onto freedom-core

**Status:** agreed on 2026-12-23, with all eight [decisions](#11-decisions). Revised the same day after Codex's review ([what changed](#14-changes-after-the-review)). The core's side and most of the app's are written; [section 15](#15-what-was-built) says where they differ from this plan. All of it goes to an [integration branch](#branches).

**Summary.** The app should embed freedom-core's own engine, the code desktop runs as `freedom-cored`, inside the app process behind one entry point in freedom-mobile-ffi. I tested this against the code: the engine builds for iOS, runs in-process on a simulator, produces the right addresses, and stops and restarts cleanly. It needs one refactor first, because today the engine exists only as a program and not as a library. Chain data and names should move first, because they hold no keys and everything else depends on them. The vault, all signing, `window.swarm`, the node identities, page requests, approvals and sends then switch over together, because a key can't live in two places, and the core signs for a page only on its own prompt or its own "Always allow" rule. The biggest risk is not the crypto, which already matches desktop exactly. It is the backup: today's wallet is backed up only by iCloud Keychain, and users were never shown their recovery phrase. iCloud Keychain stays, which needs a written exception to two of the core's key-storage rules.

**Paths in this document**

| Prefix | Tree | Revision |
|---|---|---|
| `app:` | this repo, `Freedom/Freedom/` | `22f7ab3` |
| `core:` | solardev-xyz/freedom-core | `19504c4` (just after cored 0.47.0) |
| `desktop:` | solardev-xyz/freedom-browser, `integration/rust-core`, `src/main/` | `82214bd` |
| `ffi:` | solardev-xyz/freedom-mobile-ffi | `3a61dbc` |
| `0013:521` | `core:docs/design/0013-*.md`, line 521 | |

"Inferred" marks a conclusion that no source line states and no test showed.

---

## 1. What was tested

All of this ran in throwaway copies with the public test phrases from `core:vectors/`.

| Test | Result |
|---|---|
| Swift derivation (unmodified app files) against `core:vectors/keys.json` and `identity-formats.json` | **564 of 564 values match**, for 6 phrases: seed, wallet, Bee, publisher, per-site keys, IPFS, Radicle |
| `docs/ipfs-identity-golden-vectors.md` against the core's vectors | both golden phrases are in `core:vectors/`, same values |
| `cargo check --workspace --lib` for `aarch64-apple-ios`, unmodified | passes |
| The `freedom-cored` program for iOS, unmodified | fails: 46 errors, all because `core:crates/fc-service/src/lib.rs:46` compiles to nothing on iOS |
| The same after enabling that crate for iOS (build settings only) | builds and links |
| Engine as a process on an iOS simulator | handshake works; importing "abandon … about" gives the vector addresses for wallet and Bee; unlock takes 82 ms on a Mac's CPU |
| Engine **in-process** on a thread, over socket pairs | import, stop and restart work; ready again in 6 to 9 ms with the vault locked; 20 more restarts leak no threads or files |
| Release size, stripped | 16.9 MB as a stand-alone program (upper bound); the app binary is about 67 MB |
| Adding the core's SQLite version to freedom-mobile-ffi | **Cargo refuses**: two versions of `libsqlite3-sys` can't link together ([M0](#m0-foundations)) |

**Not tested:** a real iPhone, Face ID, real Keychain items, and suspension. [Section 12](#12-what-needs-a-real-device) lists these.

---

## 2. Architecture

### The choice

| | (a) Embed the engine | (b) Bind the logic crates with UniFFI |
|---|---|---|
| Who orchestrates | the core, as on desktop | new Swift code |
| What Swift would have to rebuild | nothing that decides | vault locking and throttling, approvals, tokens, rate limits, stores, deadlines, chain and naming drivers. That is the content of `core:crates/freedom-cored/src/`: 85,108 lines including tests |
| Tests reused | the core's integration tests, against the code iOS links | only the crates' unit tests |
| Two implementations of security decisions | no | yes |
| Work needed first | a library form of the engine | bindings for about 20 crates |

**Recommendation: (a).** I looked for a reason it fails and found none. I found five conditions it has to meet.

### Five conditions

1. **A library form.** `freedom-cored` has only a program target (`core:crates/freedom-cored/Cargo.toml:17-19`). The crate gets a library beside it, and the program becomes a few lines over that library. Process start-up, parent watching, hardening and confinement are left out in an app. No code moves to another crate, so desktop's open work isn't disturbed.
2. **Errors must end the engine, not the app, and an ended engine must stay harmless.** On desktop, a malformed host message ends the process, and it restarts (about 25 places in `core:crates/freedom-cored/src/serve.rs`). In-process, the engine must stop and be recreated instead, with the vault locked. The probe shows this works. A panic must not cross into Swift; the iOS build already unwinds (`ffi:Cargo.toml:96-98`), so it can be caught at the boundary.
   - **A late write.** On desktop, exiting kills every thread. In an app, a write that passed its 2-second limit (`core:crates/freedom-cored/src/serve.rs:84-91`) can finish after the engine has ended. So every thread that writes the profile keeps the profile's lock until it is done, and the next engine waits for it. If that takes more than 5 s, the app asks for a restart.
   - **A late callback.** After the engine reports its end, it makes no further call. Swift drops answers that belong to an earlier engine.
3. **A hang can't be killed.** Desktop kills a stuck core (`desktop:core/core-deadlines.js:22-26`). In-process there is no such option, so the host shows an error and asks for an app restart. The engine's own deadlines have to be trusted.
4. **One SQLite for everything.** Ant, freedom-ipfs, Tor and the core each bring one. They must agree on a version.
5. **CI needs Apple's SDK.** The current mobile job type-checks libraries on Linux without an SDK (`core:.github/workflows/ci.yml:317-332`). The engine contains SQLite, so it needs a macOS job. That job can also run the tests, which is better than today.

### Shape

```
Swift app (host)                     FreedomMobile.xcframework (Rust)
  screens, approval sheets             freedom_core_open / _send / _close
  WKWebView bridge          frames     engine     (dispatcher, vault, approvals,
  network, Myotis, Colibri <------->              naming, chain, stores)
  scene phases                         Apple key store  (Rust, no Swift)
                                       node start: engine hands Ant and
                                       Radicle their keys, Rust to Rust
```

- **Entry point:** three C functions in freedom-mobile-ffi: open (JSON config, a callback for frames), send a frame, close. They carry the same frames as desktop, so byte streams for Swarm uploads work without a second channel (`core:crates/fc-protocol/src/stream.rs`).
- **`unsafe` stays out of the core.** It is forbidden outside `fc-sys` (`core:AGENTS.md`, rule 6), so the C layer lives in freedom-mobile-ffi, as Ant's and Myotis's do.
- **Swift side:** one `CoreClient` actor matches replies to requests and answers the core's questions (`shell.*`, `approval.*`, `eip1193.select_chain`).
- **An amendment to the design:** 0013 plans the mobile key store as a Swift callback (`0013:521`). Its `create` and `open` return the 32-byte wrapping key (`core:crates/fc-keystore/src/keystore.rs:488-503`), so Swift would hold key bytes. I propose writing it in Rust, in freedom-mobile-ffi, with the `security-framework` crate that the core already uses on macOS.

---

## 3. Map: what replaces what

### Keys, vault, signing

| Swift today | Replaced by | Notes |
|---|---|---|
| `app:Wallet/Vault/HDKey.swift`, `SLIP10.swift`, `Mnemonic.swift`, `BIP39English.swift` | `fc-keys`: `core:crates/fc-keys/src/freedom.rs:12-77` | all seven paths identical |
| `app:Wallet/Vault/Vault.swift`, `VaultCrypto.swift`, `KeychainItem.swift`, `BiometricPrompter.swift` | `vault.*`, `quick_unlock.*` (`core:crates/fc-protocol/src/methods.rs:237-256`) and the Apple key store | [section 7](#7-existing-installs) covers the import |
| Phrase and key screens (`app:Wallet/UI/RecoveryPhraseView.swift`, `PrivateKeyView.swift`) | `quick_unlock.export_mnemonic`, `.export_private_key` | the two documented exceptions |
| `app:Wallet/Signing/MessageSigner.swift` | `sign.message`, `sign.typed_data` | |
| `app:Wallet/Transactions/HDKeyStorage.swift`, signing in `app:Wallet/Transactions/TransactionService.swift:159-178` | `sign.transaction` | the core adds EIP-1559 |
| Address-only derivations in 16 places, e.g. `app:FreedomApp.swift:441` | `accounts.list` for wallets that exist, `keys.addresses` for new ones | the list answers while locked (`core:crates/freedom-cored/src/accounts.rs:2144-2162`); `keys.addresses` needs the unlock |
| `app:Wallet/Wallets/UserWalletStore.swift` | `accounts.*` (`core:crates/fc-wallet-state/src/vault_meta.rs`) | **gap:** reorder, hide |
| `app:Swarm/Feeds/SwarmFeedIdentity.swift:69-86`, `FeedSigner.swift`, `app:Swarm/Bridge/SwarmEncryptionKey.swift`, `app:Swarm/Storage/SwarmStorageService.swift:48` | `swarm.request` only: `core:crates/fc-swarm-provider` | the single method `swarm.sign_soc` is gone (`0002:473-496`), so these move with the whole Swarm provider |
| `app:Swarm/Identity/BeeIdentityInjector.swift` | **gap:** the core writes antd's format, which ant-ffi doesn't read (`core:crates/freedom-cored/src/nodes.rs:1-13`) | ant-ffi can take the identity in memory (`ant.h`, `ant_init_with_config`) |
| `app:Radicle/Identity/RadicleIdentityCoordinator.swift`, `RadicleIdentityStore.swift` | **gap:** the core seals the key for a separate process (`core:crates/freedom-cored/src/vault.rs:2730-2768`) | needs an in-process hand-over |
| `app:Wallet/OpenLV/OpenLVWalletSession.swift` (phone as signer) | **gap:** the core has only the desktop end (`core:crates/freedom-cored/src/phone.rs:1-30`) | |
| `app:Swarm/Identity/BeeKeystore.swift`, `app:IPFS/Identity/*` | nothing: no callers outside tests | delete |

### Page requests, approvals, permissions

| Swift today | Replaced by |
|---|---|
| `app:Wallet/Bridge/EthereumBridge.swift`, `RPCRouter.swift`, coders | `eip1193.request`: `core:crates/fc-eip1193`. The bridge keeps injection and transport |
| `app:Wallet/Bridge/ApprovalRequest.swift` | `approval.request`, `approval.recheck`: `core:crates/fc-eip1193/src/prompt.rs:14-199` |
| `app:Wallet/Permissions/PermissionStore.swift`, `AutoApproveStore` | `core:crates/fc-approval/src/stores/dapp.rs` |
| `app:Swarm/Bridge/SwarmBridge.swift`, `SwarmRouter.swift`, `app:Swarm/Permissions/*`, `app:Swarm/Messaging/*` | `swarm.request`: `core:crates/fc-swarm-provider/src/machine/mod.rs:92-122`. 26 of the 27 methods; `swarm_unsubscribe` stays with the app (`core:crates/freedom-cored/src/swarm/engine.rs:7-13`). **A thin Swift part stays:** prompts, file and manifest handling, the subscriptions' sockets with their limits, and closing them when a page leaves or loses its permission |
| `app:Radicle/Bridge/RadicleBridge.swift` | stays Swift: desktop's dispatcher is still JavaScript (`desktop:page/page-radicle.js`). Grants and rate limits move (`core:crates/fc-approval/src/stores/radicle.rs`) |
| `app:Wallet/Bridge/OriginIdentity.swift` | **gap:** the core has the rule only inside the Swarm provider (`core:crates/fc-swarm-provider/src/stores/origin.rs:22-170`), without `tez://` |
| Nonce, broadcast order and receipts: `app:Wallet/Transactions/*` | **gap:** still JavaScript on desktop, about 4,100 lines; the core's step for it, APR-6, is deferred (`0012:490`, `0012:963`) |
| `app:Wallet/Transactions/WalletTransactionHistoryStore.swift` | `payments.*`; existing rows are [imported](#the-other-stores), and pending ones are checked again |

### Naming and chain data

| Swift today | Replaced by |
|---|---|
| `app:ENSResolver.swift`, `CCIPResolver.swift`, `ContenthashDecoder.swift`, `UniversalResolverABI`, `QuorumLeg`, `QuorumWave`, `AnchorCorroboration.swift`, `EthereumRPCPool.swift`, `MyotisENSClient` | `naming.*`: `core:crates/fc-naming` |
| `app:Tezos/*` | `naming.resolve_tezos` |
| `app:Wallet/RPC/ChainDataRouter.swift`, `ChainDataAdmission.swift`, `ChainDataSource.swift`, `QuorumChainTier.swift`, `LogScanRouting.swift` | `chain.*`: `core:crates/fc-chain` |
| `app:Wallet/Transactions/GasOracle.swift` | `chain.fee_quote`, `chain.fee_reference` |
| `app:Onchain/OnchainAppLoader.swift` | loading and trust: `chain.html` (`0006:158-202`). The page handler and gate stay |

About 6,500 to 7,000 lines of naming and chain code can go (my estimate from the file list).

**Stays in Swift:** all screens, tabs, history, bookmarks, ad blocking, camera and location permissions, the token list, Chainlist and custom chains, the limits on light-client calls that outlive their timeout (`app:Wallet/RPC/ChainDataAdmission.swift:161-172`), trust icons and warning pages, `rad://` and `bzz://` page handlers, Myotis checkpoint recovery, and the envelope around Ant's chain requests.

---

## 4. Where behavior differs, and who wins

Desktop is the reference. "Core" below means the app changes.

| Topic | App today | Core | Wins, and why |
|---|---|---|---|
| **Vault file** | random key and blob in the Keychain, no password | `identity-vault.json` with a password, 900,000 PBKDF2 rounds | **Core.** iOS uses desktop's Quick Setup: a random password nobody sees, opened by Face ID (`0013:106-120`) |
| **Derivation** | seven paths | the same | no difference |
| **Name order** | Myotis, Colibri, quorum, direct | Myotis, quorum, direct (`0004:165`, `0004:296`) | **Core.** It doesn't accept Colibri's contract calls as proof (`0014:145-154`) |
| **Name quorum (M of K)** | 2 of 3, random order, only errors start a second wave | 2 of 3, one vote per provider, a lone answer also starts one (`0004:178`, `0004:248-257`) | **Core.** Two addresses of one provider no longer count twice |
| **Quorum not possible** | lookup fails | one source answers, labelled unverified (`0004:244-246`) | **Core.** The app then shows its "unverified" warning page, if that setting is on (`app:BrowserTab.swift:763`), and the honest label either way |
| **Myotis time limit for names** | 5 s, then the next source | up to 120 s (`0004:130-132`) | **App.** The host may answer "timeout" at 5 s without a core change (`0004:128`). It is one budget for the whole lookup, not 5 s per step (C2) |
| **Agreed contract errors** | M equal errors are a verified answer (`app:Wallet/RPC/QuorumChainTier.swift:6-13`) | each error is a failed source (`0005:382`) | **App**, made stricter. Pages need the error data. Two errors count as equal only when code **and** returned data match. Connection failures never count. Already an open question in the core (`0005:1267`) |
| **The user's choice of sources** (e.g. only their own RPC server; `app:SettingsStore.swift:466-496`) | respected | set by the host's policy | **App.** The choice is carried over exactly. An own server is never replaced by public ones, and its answers stay marked "your server", not "unverified" (`core:crates/fc-naming/src/session/ens/quorum.rs:594-608`). With every source switched off, the app asks |
| **Reverse names** | checked by one source | quorum, forward check, normalization (`0004:329-377`) | **Core** |
| **Approval** | answer in Swift, side choices written by the sheet | one-time token bound to site, document, account and content (`0012:265-300`) | **Core** |
| **Auto-approve** | transactions only, no expiry, no limits | 30 days, rate limits, fee check; also signatures (`0012:417-438`) | **Core.** Existing rules are not imported; sites ask once more, as on desktop (`0012:424`) |
| **Nodes at launch** | Swarm and Radicle start without Face ID | Bee starts; Radicle waits for the unlock (`0008:905-916`) | **iOS** ([D4](#11-decisions)) |
| **Account per site** | all sites follow the active wallet (`app:FreedomApp.swift:438-444`), also when a wallet is added | each site keeps the account chosen at connect | **Core** ([D7](#11-decisions), [what it means](#one-wallet-per-site-d7-decided-2026-12-23)) |
| **Changing chain** | asks | doesn't ask; the send sheet names the chain | **Core** |
| **Wallet and `window.radicle` on raw `ipfs://`, `ipns://`, `rad://` addresses** | refused (`app:Wallet/Bridge/OriginIdentity.swift:28-46`) | allowed | **Core** ([D8](#11-decisions)) |
| **Wallet and `window.radicle` on plain `http://`** | refused | allowed: the core has no rule by scheme (`core:crates/fc-eip1193/src/lib.rs:117-168`) | **App**, for now ([D8](#11-decisions)). The Swift bridge refuses the page before it asks the core. If both apps agree on one rule later, it moves into the core |
| **Fees** | old-style, 25% headroom | EIP-1559, tip floor (`0005:723-849`) | **Core** |
| **Page's own gas, gas price and nonce** | used as given (`app:Wallet/Bridge/TransactionParamsCoder.swift:9-59`) | ignored: the core estimates and prices the send itself (`core:crates/fc-eip1193/src/send.rs:273-297`) | **Core** |
| **Page names another network than the one selected** | refused (`app:Wallet/Bridge/EthereumBridge.swift:313-317`) | ignored; the prompt opens on the selected network (same place) | **App.** It stops a payment on the wrong network. Goes into C6 |
| **Typed data** | web3.swift | the core's encoder, checked against 537 desktop vectors | **Core** |
| **Idle lock** | none; locks after 5 minutes in the background | 15 minutes idle, counting sleep (`core:crates/freedom-cored/src/clock.rs:1-13`) | **both:** the core's idle rule plus the app's background rule |
| **`publishFiles` with a text value** | read as base64 | refused | **Core.** A page-visible change; name it in the release notes |

### One wallet per site (D7, decided 2026-12-23)

Switching the active wallet no longer touches connected sites. It comes with [the switch](#the-switch).

- **Connect:** the sheet offers all visible wallets, with the active one selected (desktop: `src/renderer/approvals/approvals-kinds.js:255-265`).
- **Changing a site's wallet:** disconnect it in Connected sites, then connect again. Desktop has no other way either. The core allows no direct change on purpose: a site's account comes only from the core's own connect prompt (`core:crates/freedom-cored/src/approvals.rs:2609-2613`). A picker in Connected sites would need a core change first.
- **Sign and send sheets name the wallet.** Today they don't (`app:Wallet/UI/ApproveSignSheet.swift`, `app:Wallet/UI/ApproveTxSheet.swift`). It matters now, because a site's wallet can differ from the active one. The core supplies the account with each prompt.
- **On update,** each connected site keeps the wallet it has at that moment, which is the active one. The import turns the stored address into the core's account number; an address that belongs to none of the user's wallets is not imported, and that site asks again.
- **Hiding a wallet** disconnects its sites, as deleting one does on desktop, where the core does it with `accounts.remove` (`desktop:identity-manager.js:1878-1884`). Hiding is the only kind of delete iOS has.
- **Deleted:** `reassignAllGrants` and what calls it. Its comment says desktop does the same; it doesn't.
- **Not covered:** the phone as signer for a desktop (OpenLV). It refuses a request for a wallet that isn't the active one (`app:Wallet/OpenLV/OpenLVWalletSession.swift:202-212`). C6 decides that.

---

## 5. What iOS supplies

| Adapter | Proposal |
|---|---|
| **OS key store** | Rust, in freedom-mobile-ffi. *With Face ID or passcode:* a Secure Enclave key wraps the 32-byte wrapping key, with `userPresence`. Never `biometryCurrentSet`, which would lose the wallet when Face ID is set up again (`0013:727`). *Without a prompt* (for the node keys): a Keychain item for this device only. The core needs a new backend name beside its three (`core:crates/fc-keystore/src/keystore.rs:58-93`) |
| **Storage** | a new folder, `Application Support/freedom-core/`. New on purpose: `swarm-storage-claims.json` exists today under the same name in another format. Files stay readable after the first unlock of the phone, so the nodes can start |
| **Network** | `URLSession` for `shell.rpc` and `shell.tezos`, with the core's redirect, size and retry rules (`0004:589-596`). `shell.gateway` must check the address **at connect** (`0004:514-530`), which `URLSession` can't do (inferred); it needs Network.framework or a Rust client |
| **Light clients** | Swift answers `shell.verified` from Myotis and Colibri. Two Myotis calls need wrappers (code, storage); call and estimate have them (`Packages/SwarmKit/Sources/MyotisKit/MyotisNode.swift:626-659`). A private tab's requests go to a Colibri store in memory, and a request that doesn't say which tab it is for counts as private |
| **RPC configuration** | Swift sends endpoints as references, never addresses, with a number per provider and a chain-ID check first (`0005:295-326`) |
| **Clock, randomness** | the core's own: they work on iOS as they are |
| **Page context** | origin, top page's origin, frame, whether the AI agent is in control, and a document handle. The handle is unique across tabs and paired with a random value per document, because a counter per tab can't tell two tabs' first pages apart. It ends on navigation, on closing the tab and when WebKit's page process dies. It is checked when a prompt opens, when it is answered, just before the effect, and when an event is delivered. A name-based `ipns://` page also carries its key (`core:crates/fc-protocol/src/message.rs:80-101`) |
| **Approval sheets** | today's sheets, plus: an account picker when connecting, the wallet's name when signing and sending, a typed-data hash with chain warnings, a fee warning to confirm, a "no estimate" state, and "Always allow" for signatures |

---

## 6. Lifecycle

| Event | Proposal |
|---|---|
| App goes to the background | the core is told (`host.lifecycle`, new). After 5 minutes away it locks on return, as today. The rule sits in the core, so Android gets it too |
| Suspension | no code runs, so keys stay in memory until the app returns. **Same as today.** Desktop has the same open question (`0001:638`) |
| Return | the core checks both lock clocks before it answers anything, and before it runs anything that was still waiting |
| Requests in flight | the connections are dead; they fail and pages get an error. A sent transaction stays "uncertain" until checked, never resent |
| iOS ends the app | the engine starts locked. Prompts are gone |
| File locks | the engine holds a file lock while it runs (`core:crates/freedom-cored/src/gate.rs:7`). iOS can end a suspended app that holds one. Reports concern folders shared between apps, which this app doesn't use ([1](https://developer.apple.com/forums/thread/655225), [2](https://inessential.com/2020/02/13/how_we_fixed_the_dreaded_0xdead10cc_cras)). **Must be checked on a device** |
| Page navigates or tab closes | every open prompt is answered `closed`, and the core refuses to act for a page that is gone (`core:crates/fc-eip1193/src/prompt.rs:251-284`) |

---

## 7. Existing installs

> The core's designs 0019 to 0021 are what was built, and they go further into detail. Where this section says something else, they count ([section 15](#15-what-was-built)).

### What exists

| Item | Where | Note |
|---|---|---|
| Phrase, encrypted | Keychain, service `com.freedom.wallet`, `blob` (`app:Wallet/Vault/VaultCrypto.swift:47-54`) | normally **synced through iCloud Keychain**; this device only when the phone had no passcode |
| Its key | same service, `dek` | stored like the phrase. A third kind wraps it with a Secure Enclave key; the app never selects that kind, but can read it (`app:Wallet/Vault/VaultCrypto.swift:20-24`) |
| Which kind it is | same service, `level` | three separate items, so iCloud can deliver one without the others |
| Bee node key and its nonce | `Documents/swarm/identity.json` (`Packages/SwarmKit/Sources/SwarmKit/SwarmNode.swift:241-289`) | exists without a wallet too |
| Radicle key | Keychain, `freedom.radicle`; without a wallet, in the Radicle folder | this device only |
| Wallet names, active wallet | UserDefaults (`app:Wallet/WalletDefaults.swift:8-12`) | |
| Site permissions, feeds, storage claims, history | SwiftData and JSON files | feed identities must map exactly, or a feed changes owner |

### The iCloud backup stays (D1, decided 2026-12-23)

- iCloud Keychain is the only backup most users have. Setup never shows the phrase (`app:Wallet/UI/VaultCreateView.swift:4-7`).
- The core's vault is a file plus a key that stays on one device. It doesn't come back after deleting the app or moving to a new phone. So the core needs a backup beside it.
- Deleting a synced item deletes it on **all** the user's devices. Apple's own header says so (`SecItem.h`, on `kSecAttrSynchronizable`). An iPad still on the old build would lose its wallet.

**How it works**

- The core's vault is what the app uses. The iCloud copy is read only to restore, never to sign.
- Encryption as today: the phrase under a random 32-byte key (AES-GCM), both in iCloud Keychain. Rust reads and writes them; Swift never sees the phrase.
- **Every wallet gets a copy of its own,** under a name with a random ID, also a wallet that is imported from the old app. A copy never changes once it is written.
- **The old app's copy stays as it is,** so old builds on other devices keep working. It isn't the only backup any more, because the old app uses the same three names for every wallet and replaces what is there (`app:Wallet/Vault/KeychainItem.swift:42-64`). An old iPad could overwrite it.
- **A copy counts only when it is complete:** all parts present, decrypted, and giving a valid phrase. A part that hasn't arrived yet means "not there yet", never "no wallet".
- **Local and synced items are read separately.** Today's code takes whichever it finds first (`app:Wallet/Vault/KeychainItem.swift:28-38`). If several wallets turn up, the user picks one by its address.
- A restore asks for Face ID or the passcode first, as today. That check is made by the app, because iCloud Keychain doesn't sync items that carry their own (`app:Wallet/Vault/KeychainItem.swift:17-21`).
- **Without a device passcode** the copy stays on this phone, as today's wallet does there. It covers a damaged folder, not a lost phone.
- **Two devices that update separately** each make a copy of the same wallet. A restore shows it once, by address.
- **Wiping a wallet** deletes the copy this device made. An interrupted deletion continues at the next start, before any restore is offered.
- **The old app's copy** is deleted only as a separate question, which names the address it holds and says that devices on the old version lose their wallet. It can't be made part of the wipe: the three items are deleted by name, and another device may have put a different wallet there a moment before (`app:Wallet/Vault/KeychainItem.swift:60-75`). If it stays, it can still be restored, and the app says so.

**What the core must allow.** Two rules in its AGENTS.md (rule 4) forbid this: key-store items hold wrapping keys only, and a secret is never stored next to the thing it protects. The exception covers this one backup, on Apple's mobile platforms only (C4). Its cost: whoever gets into a user's iCloud Keychain gets the wallet. That is already so today.

**Known gap:** the app shows "iCloud Keychain backup" whenever the phone has a passcode (`app:Wallet/Vault/VaultCrypto.swift:107-121`). It never checks that iCloud Keychain is on, and an app can't check. So it will say that the copy was handed to iCloud Keychain, not that it arrived. Hence the optional reminder to write down the phrase.

### The import

It has to survive being interrupted anywhere: iOS can end the app at any moment.

**An import record** in the new folder is written before anything else changes. It holds a random ID, the kind and address of the source, and the step reached. No secrets. The new vault can't be used before the record says "done", so a half-made one is always recognisable.

| Step | What happens | If interrupted here |
|---|---|---|
| 1. Look | read every old copy, change nothing. "None", "can't read", "incomplete" and "several" are different results (today's code mixes the first two, `app:Wallet/Vault/VaultCrypto.swift:59-63`) | starts again |
| 2. Record | write the import record, with the address | continues at 3 |
| 3. Copy | write the wallet's own backup copy, read it back, decrypt it, compare the address. From here on, every step reads this copy, so it no longer matters what another device does to the old one | a complete copy is kept and never written again. An incomplete one is thrown away, and a new one gets a new ID |
| 4. Vault | Rust imports the phrase. The core makes the password (new; desktop's host makes it today, `desktop:quick-unlock.js:346`) and stores it for opening in the same step | if the vault opens and gives the recorded address, it continues. A cancelled or failed prompt only means: ask again later. The vault is made again only when its key is gone for good **and** the copy still gives the recorded address. A vault that no record explains is never touched |
| 5. Other data | wallets, permissions, Swarm data, payments ([below](#the-other-stores)), each read back and compared | repeats the ones not marked complete |
| 6. Verify | restart the engine, open the vault, compare all addresses with the phrase in the copy, read a second time | verifies again |
| 7. Done | recorded, once every file and folder is safely on disk (the core says when it isn't: `durable: false`) | |
| 8. Clean up | delete old copies that are no longer needed | tries again at each start |

- **"Open"** means Face ID or the passcode, or no prompt at all on a phone without a passcode ([below](#opening-the-new-vault)). That holds in every step.
- **When:** at the first unlock in the new build. One Face ID prompt, or two if iOS doesn't let the check in step 6 reuse the first one.
- **Who:** a small importer in Rust, in freedom-mobile-ffi. **The phrase never reaches Swift:** the core returns it today when it creates a wallet (`core:crates/freedom-cored/src/vault.rs:3860-3877`), so on phones it needs a form of create, restore and recovery that answers with addresses only (C4). Swift still handles words the user types in, and shows the phrase when the user asks for it.
- **On a mismatch or an unreadable item:** stop, keep everything old, tell the user, offer to try again.
- **Until it is done,** the old data is read-only. Connecting a site, publishing and buying storage wait for it.
- **Step 8** deletes the old copy of a device-only wallet, because its new copy is on the same phone. The old synced copy stays.
- **There is no way back to the old vault:** its code is gone in this version. Until the record says "done", the app offers only to continue the import.

#### Independent checks

Comparing a phrase with itself proves little, so step 6 also looks at addresses the old app wrote down. It stops only on a proven conflict: the new vault gives another address than the old phrase.

| Old record | Meaning |
|---|---|
| Permissions given to the active wallet, the Bee node's address | a match confirms the phrase, and the app logs it. A difference proves nothing: a permission doesn't say which wallet setup it comes from (`app:Wallet/Permissions/DappPermission.swift:8-12`), and the node may never have been the wallet's. Such a permission isn't imported; the site asks again |
| Payments of an earlier wallet | kept as history |
| Nothing recorded (a fresh restore) | fine, and logged |

#### Opening the new vault

- **The kind of protection follows the old wallet.** A synced or Secure Enclave wallet always needs Face ID or the passcode. A cancelled or failed prompt never leads to a weaker kind; the wallet stays locked and asks again.
- **A phone without a passcode** opens the wallet without a prompt only if its old wallet did so too, and the user confirms a warning.
- **A synced wallet on a phone whose passcode was removed** stays locked, as today, until there is a passcode again. The import waits.
- **The folder can arrive without its key:** a phone restored from a backup gets the files, but the key stays on the old phone. The app then offers to restore from the iCloud copy or the phrase. It accepts only the same wallet and keeps all other data in the folder (new, C4).

#### The nodes' identities come first

The nodes start before the first unlock, and exist without a wallet. So their keys move in a step of their own, at the first start of the new build, before anything is cleaned up or created.

- **Kept exactly:** Bee's key and nonce, Radicle's key and folder, whether or not they belong to the wallet.
- **Sealed again** in Rust for this phone only, without a prompt. The old file and item are deleted only after the node reports the same Bee address, overlay and storage batches, or the same Radicle ID.
- **A node whose key isn't the wallet's** (an anonymous node, or a switch that was interrupted) keeps running as it is. Changing it is offered to the user, because its storage and funds belong to the old key.
- **Wiping or replacing a wallet** stops the nodes first, cancels starts that are waiting, and deletes the sealed keys that belong to that wallet. A node with a key of its own keeps it: it may be the only one.
- **Trap:** a missing `BeePassword` Keychain item makes the app wipe the Swarm folder (`app:FreedomApp.swift:703-712`). That check goes in the same change as the item.

#### The other stores

Each is read on its own, not by walking through the permissions: feeds and storage outlive a site's disconnect.

| Store | Must hold afterwards |
|---|---|
| Wallets | every index ever used, hidden ones too, with order, names and the active one. Each address is derived and compared. The core allows 1,000 wallets and names of 32 characters; longer names are shortened |
| Site permissions | bound by address. One for an address that isn't a wallet of this phrase isn't imported; that site asks again. Disconnected sites stay disconnected |
| Feeds | site, name, topic, owner, manifest, times, and **which of the three kinds of key** signs them: the old per-site number, the new one, or the Bee wallet. Mixing them up changes the owner (`app:Swarm/Feeds/SwarmFeedIdentity.swift:69-86`, `core:crates/fc-swarm-provider/src/stores/feeds.rs:4-34`). Each owner is derived again and compared |
| Storage claims | every batch, also those of disconnected sites. An unreadable file stops the import; it is never an empty one (`app:Swarm/Storage/SwarmStorageClaimStore.swift:98-108`) |
| Payments | all rows with their state. Pending ones are checked again on chain |
| Published sites | history and manifests, also those detached from their site |
| Radicle permissions | imported. Writes ask again, because the core has one permission per kind of write |
| "Always allow" rules | not imported ([defaults](#11-decisions)) |

- **The old data stays readable** until the import is done, however many times the app starts without an unlock. It shares one database with tabs and bookmarks (`app:FreedomApp.swift:54-59`), so the old tables, and the code that reads them, stay until this phone's import is done. A user may skip the version that brought it, or not open the wallet for months.
- **After reinstalling from the phrase alone,** the main wallet comes back, and every key can be derived again. The lists don't come back, because only the phone has them: further wallets, connected sites, feeds with their names and manifests, storage claims, history. Same as today.

The old Swift vault code is deleted in this release. The Rust reader for old copies remains, because old devices may still write them.

---

## 8. Changes to freedom-core

Each needs its design amendment merged first, then the code. Every pull request gets the cross-model review, and `cargo deny check` must pass.

| # | Design change | Contents | Desktop sees it? |
|---|---|---|---|
| **C1** | new `0018: the engine in an app's own process`; amends 0001, 0013 (SQLite) and 0017 | the engine as a library; transport and log from the app; stop and start again, with the profile's lock held until the last write ends; `host.lifecycle`; a macOS CI job for iOS | no |
| **C2** | 0004 | the core runs the whole Myotis name lookup, under one time limit for all its steps. Today the host does part of it (`0004:119`, `desktop:ens/myotis-resolver.js:50-102`). Removes "no mobile driver" (`0004:36`) | **yes:** desktop deletes that file |
| **C3** | 0005, 0003 | agreed contract errors count as verified, compared by code and data, from independent providers; a named error when sources disagree on a block; removes "no mobile driver" (`0005:46`) | **yes** |
| **C4** | 0013, and rules 3 and 4 in AGENTS.md | Apple key store in Rust; password made by the core; create, restore and recovery that answer with addresses only; the backup copy, with its exception to rule 4, and to rule 3 for handing it to the Rust code in freedom-mobile-ffi that stores it; a restore into an existing profile when its key is gone, for the same wallet only; finishing an interrupted import; deleting a vault with Face ID (`vault.delete` needs a password today, `core:crates/freedom-cored/src/vault.rs:2779`); one-time imports for permissions, Swarm data, payments and published sites; hidden wallets and order | small additions |
| **C5** | 0008, and rule 3 in AGENTS.md | in-process hand-over of the Bee and Radicle keys, Rust to Rust, never over the protocol; on phones, both nodes may start before the first unlock (D4); keeping a node's key that isn't the wallet's; stopping the nodes and deleting their keys before a wallet is wiped or replaced | no: Radicle still waits for the unlock there |
| **C6** | 0012 | a remote-signer session for OpenLV: never stored, never auto-approved, each approval good for one request and bound to its session, wallet, network and content; refuse a send whose `chainId` isn't the selected network | the refusal, **yes** |
| **C7** | 0011, 0012 | one shared function for a page's permission key, with vectors, including `tez://` | **yes:** desktop can drop its copy |
| **C8** | new design for **APR-6** | nonce, order of saving and sending, broadcast, resend, finality. The signed transaction is saved before it is sent, so an app that ends in between knows about it. Covers sends from the wallet, from pages, from OpenLV and from Ant. Needed before the core sends anything on a phone | **yes:** replaces about 4,100 lines there |
| **C9** | 0002 | allow `:` in the type names of typed data; Hyperliquid signs `HyperliquidTransaction:Withdraw`. Needed before the switch | **yes:** such signatures work again |

**freedom-mobile-ffi:** F1 one SQLite version; F2 link the engine and add the three C functions; F3 the Apple key store and the iCloud backup; F4 the importer; F5 start Ant and Radicle with keys from the engine.

---

## 9. Milestones

**The order is decided (D2).** It differs from the brief, which put the vault first. Two facts force it:

- The core's page requests read the chain for estimates and fees (`core:crates/freedom-cored/src/chain.rs:90-114`), so chain data can't come last.
- When the vault moves, Swift has no keys left. Everything that signs has to move with it, including `window.swarm`, the node identities and OpenLV. "Vault first, signing later" would need a key export in between, which the rules forbid.
- The core signs for a page only on an answer to its own prompt, or under an "Always allow" rule it keeps itself (`core:crates/fc-protocol/src/methods.rs:331-334`, `core:crates/fc-approval/src/kind.rs:83-97`). So the old approval screens can't be kept on top of the new vault, and **M2 and M3 switch over together**. They stay separate as steps of the work.

### Branches

As on desktop, where `integration/rust-core` plays this role:

- **`integration/freedom-core`** in this repo takes every pull request of the move. `main` stays the public TestFlight version.
- **Bug fixes** go to `main` first. `main` is then merged into the integration branch, after every fix and at least weekly, so the two don't drift apart.
- **A fix in code the integration branch has already replaced** is made twice: in Swift on `main`, and in the core if the core has the same bug.
- **freedom-mobile-ffi** needs an integration branch too, because `main` may still need small library updates. The app pins an exact release and checksum (`Packages/SwarmKit/Package.swift:37-40`), so a release for one branch never reaches the other.
- **freedom-core** changes go to its own `main`, under its own rules.
- **CI** runs on pull requests to any branch, and on pushes to `main` and the integration branch (`.github/workflows/ci.yml:26-30`).
- **On a phone** both versions share one app ID, so only one can be installed. For everyday testing, integration builds get an ID of their own, without the default-browser entitlement, which Apple granted for the real ID only. The wallet import can only be tested under the real ID.
- **At the end** the integration branch merges into `main` and ships as one new version. M1 could ship earlier if that turns out to be useful, but only for reading and names: sending stays on today's path until the switch.

### M0. Foundations

C1, F1, F2. Nothing changes for users, except that Ant, freedom-ipfs and Radicle run on a newer SQLite. The new library stays internal until that is tested.

- **SQLite:** Ant goes from rusqlite 0.39 to 0.41. So does freedom-ipfs, by taking the version desktop already uses; the release in the app today is still on 0.39. Tor's crates (arti) go to 0.49; only Android's build has them. Radicle uses the copy the others bring (`ffi:Cargo.toml:88-94`).
- **Proof:** exactly one SQLite in the finished library, and the existing databases of Ant, freedom-ipfs and Radicle open after the update and after a restart.
- **Proof:** the core's tests run on an iOS simulator in CI: the scenarios that drive the engine as a process, and a set of their own that runs it in-process and covers stopping, starting again and late writes. The core's tests start a program and some end it on purpose (`core:crates/freedom-cored/tests/common/mod.rs:101-175`), so those can't all run in-process.
- **The first start** is empty: a folder of its own, no node folders, no old data moved, the 15-minute idle lock.
- **Proof:** the device checks in [section 12](#12-what-needs-a-real-device). They decide details of M2, so they come now, with small throwaway probes for the ones that need F3 or F5.

### M1. Chain data and names

C2, C3 and the Swift adapters. No keys involved, and the largest deletion.

- **Users get:** honest trust labels, names checked by two providers wherever two can answer, code and storage reads proven by Myotis.
- **Proof:** `chain-replay.json` (345 scenarios) and `naming-replay.json` (202) replayed through the real Swift adapters, as desktop does. Added cases: only an own server configured, a single provider, no provider, private tabs, and calls that end after their time limit.
- **Sending** isn't part of it. Swift keeps its own way to send until the switch.
- **Ant's log scan** follows the core's order: the quorum, then one server. Ant's own direct route is removed.
- **Deleted:** the naming and chain files in section 3, with tests converted. What sending still needs stays until the switch: broadcast and its path through the router (`app:Wallet/RPC/WalletRPC.swift:198-199`, `app:Wallet/RPC/ChainDataRouter.swift:319`).

### M2. The wallet's keys

C4, C5, C6, C7, C9, F3, F4, F5.

- **Moves:** vault, its backup, derivation, accounts, the wallet's own signing, `window.swarm`, Bee and Radicle keys, OpenLV signing, and the [import](#7-existing-installs).
- **Between M2 and M3,** builds of the integration branch refuse signatures and sends that a page asks for through `window.ethereum`. `window.swarm` works, because its rules are the core's already in M2. Nobody but us gets those builds.
- **Swarm** switches with its permissions and its data in one step (`grant_moved: swarm` and `store_moved: swarm_stores`).
- **Proof:**
  - `keys.json`, `identity-formats.json`, `signing.json`, `stores.json` and `swarm-grammar.json` pass in-process; `swarm.json` and `streams.json` pass through the Swift bridge;
  - an import test for each kind of old wallet, and for none, several, incomplete and unreadable copies;
  - the import is ended before and after every write, and continues correctly;
  - every byte that reaches Swift is searched for the phrase and the keys, on success, on errors and during recovery;
  - two devices: restore on a new phone, a second wallet, and an old iPad that overwrites or deletes the old copy;
  - the Bee overlay address, storage batches, feed owners and Radicle ID stay the same.

### M3. Page requests, approvals and sends

C8 first, then EIP-1193 dispatch, permissions, "Always allow", sends.

- **Proof:** `eip1193.json` and `approvals.json` end to end; negative tests that cross answers between prompts, pages and tabs; a send interrupted at every step never pays twice, for the wallet, pages, OpenLV and Ant.

### The switch

One pull request makes the core the only vault, signer and approver, and deletes the old code: the vault, HD keys and signers, the Swarm bridge's logic, the router, the approval model, the permission stores and the nonce tracker. web3.swift goes too, if nothing else needs it.

### M4. Optional

`dweb.open` for page loading (`0006:55-132`), Radicle's dispatcher once desktop's is in Rust, Android.

---

## 10. Gaps

### freedom-core lacks something iOS has

| Gap | Goes where | Why |
|---|---|---|
| Phone as signer (OpenLV) | **core** (C6) | it decides what gets signed |
| Refusing a send for another network | **core** (C6) | money safety; desktop gains too |
| Node keys for in-process nodes | **core** (C5) | keys must not pass through Swift |
| Deleting a vault without a password | **core** (C4) | Face ID users have none |
| Importing existing permissions, feeds, storage claims and payments | **core** (C4) | a wrong mapping changes a feed's owner |
| Restoring a wallet into a profile that lost its key | **core** (C4) | it must refuse another wallet |
| Agreed contract errors | **core** (C3) | trust decision; desktop gains too |
| Named error when sources disagree on a block | **core** (C3) | a security signal |
| Permission key for `tez://`, shared | **core** (C7) | it feeds key derivation |
| Typed data with `:` in a type name | **core** (C9) | the core refuses it (`core:crates/fc-evm/src/eip712.rs:116-125`, tested), so Hyperliquid withdrawals can't be signed; ethers and today's iOS app sign them |
| Hidden wallets, order | **core** (C4) | a freed index would be handed out again (`core:crates/fc-wallet-state/src/vault_meta.rs:1322-1344`) |
| Blockscout as a second log source | **drop** | it has refused apps since 2026-11-06; desktop and the core removed it ([D6](#11-decisions)) |
| iCloud backup of the wallet | **core** (C4), stored through freedom-mobile-ffi | the phrase must not pass through Swift |
| `rad://` pages, error pages, trust icons | **iOS only** | display and node access |
| Deleting one payment | **drop** | desktop only clears all (`0013:427`). A single upload can still be removed: the core has that |

### iOS lacks something the core expects

Provider numbers and chain-ID checks for endpoints; a connect-time address check for gateways; document handles; the new sheet states in section 5; a separate Colibri store for private tabs; per-write prompts for Radicle (one grant covers all writes today, `app:Radicle/Bridge/RadicleBridge.swift:306-324`). All but the first two of these are written now ([section 15](#15-what-was-built)).

---

## 11. Decisions

In the order they block work.

| # | Question | Recommendation |
|---|---|---|
| **D1** | Does iCloud Keychain stay as the wallet's backup? | **Decided 2026-12-23: yes, for now.** See [section 7](#the-icloud-backup-stays-d1-decided-2026-12-23) and [section 13](#13-later-secure-enclave-and-passkeys) |
| **D2** | Accept the changed order: chain data and names first, then all keys in one release? | **Decided 2026-12-23: yes.** The review added that page requests and sends switch over with the keys |
| **D3** | Move nonce and broadcast (APR-6) into the core before iOS page sends? | **Accepted 2026-12-23: yes.** Otherwise I'd port desktop's JavaScript to Swift and throw it away later |
| **D4** | May Swarm and Radicle start before the first unlock, from keys sealed on the device? | **Decided 2026-12-23: yes, as today.** Otherwise `bzz://` and `rad://` pages would wait for Face ID after every app start. The two node keys are stored for this phone only and open without a prompt; wallet keys still need Face ID. Desktop's Bee already works this way. For Radicle, desktop's rule (`0008:905-916`) stays on desktop, and the design gets an exception for phones (C5) |
| **D5** | May the core take over the Myotis name lookup, changing desktop too? | **Decided 2026-12-23: yes.** Otherwise Swift keeps a second resolver. On desktop, users see no difference: a step that runs in JavaScript today moves into the core, and `desktop:ens/myotis-resolver.js` is deleted |
| **D6** | Keep Blockscout as a second check for the Swarm wallet scan? | **No** (corrected 2026-12-23; I first recommended keeping it). It answers apps with a bot challenge (HTTP 403, checked 2026-12-23). The core already has desktop's replacement: the quorum first, then one server for a span no quorum can serve (`0005:1228-1230`). Ant re-reads every batch and chequebook that server names, so it can hide one but not invent one |
| **D7** | One account per site, chosen at connect, instead of all sites following the active wallet? | **Decided 2026-12-23: yes, as on desktop.** Otherwise every connected site learns the new address and can link the two wallets. See [section 4](#one-wallet-per-site-d7-decided-2026-12-23) |
| **D8** | Allow the wallet on `ipfs://`, `ipns://` and `rad://` pages opened by their raw address? Pages opened by name (`.eth`, `.tez`) and `bzz://` pages already have it. The same check decides about `window.radicle` | **Decided 2026-12-23: yes, as on desktop.** The user still approves each site. It comes with the switch. Plain `http://` stays refused on iOS until both apps decide together, because anyone on the network can change such a page |

**Defaults I'll use unless you object:** auto-approve rules aren't imported; no prompt for changing chain; the 5-minute background lock stays; hidden wallets and order move into the core; hiding a wallet disconnects its sites; phones without a passcode keep working without a prompt, as today, with a warning; new and existing users get an optional reminder to write down the recovery phrase.

---

## 12. What needs a real device

| Question | Decides |
|---|---|
| Do Keychain items survive deleting the app, and what does a restore to a new phone bring back? Apple calls the first undocumented ([1](https://developer.apple.com/forums/thread/36442), [2](https://developer.apple.com/forums/thread/72271)) | the import (M2) |
| Does deleting on one device remove the wallet from a second one on the old build? Can a new wallet replace an older iCloud copy? In which order do the three parts arrive on a new phone? | the backup (M2) |
| Does iOS end the app for the engine's file lock during suspension? | C1 |
| How long do 900,000 PBKDF2 rounds take on the oldest supported iPhone? | the unlock screen |
| Does the Secure Enclave path work from Rust, and can the import do with one Face ID prompt? | F3 |
| Do the Bee overlay address and storage batches survive the change to an in-memory identity? | F5 |

All with test phrases only.

---

## 13. Later: Secure Enclave and passkeys

Not part of this migration. Recorded so that nothing here blocks it.

**The Secure Enclave is already in this design** for daily use: it wraps the key that opens the vault ([section 5](#5-what-ios-supplies)). It can't replace the backup, because its keys never leave the one phone. It also can't sign for an Ethereum account, a Bee node or Radicle: it has P-256 and post-quantum keys (CryptoKit in the iOS 27.2 SDK), and those need secp256k1 and Ed25519.

**Instant Wallet** ([source](https://github.com/clawdbotatg/instant-wallet), read at `726bf5d`) avoids that limit by changing the account:

- The account is a Safe contract. Its first owner is a passkey, a P-256 key (`web/lib/safe/core.ts`, `web/lib/passkey.ts`). There is no recovery phrase.
- The passkey is not tied to the Secure Enclave. It syncs through iCloud Keychain, as its own privacy page says (`web/app/privacy/page.tsx`).
- Behind it is a recovery contract: by default the BuidlGuidl DAO can replace the keys after 7 days unless the user cancels (`web/lib/safe/config.ts`, `docs/WALLETBEAT.md`).
- A server pays the gas and takes a fee from the wallet (`web/app/api/safe/relay/route.ts`). The passkey is tied to the domain instantwallet.io (`docs/PLAN.md`).

**Two things we could take from it**

1. **Lock the iCloud backup with a passkey.** A passkey can return the same 32 secret bytes on every device it syncs to (the PRF extension, iOS 18 and later). Used as the backup's key, the phrase no longer lies next to its key, and iOS itself enforces Face ID. That would remove the exception to the core's rules. It needs a domain we control for good. It doesn't help against someone who has the user's whole iCloud Keychain.
2. **A passkey as an owner of a Safe,** as an extra account type. The core's Safes accept local, Ledger and phone owners, not passkeys. This needs a design for both apps. The recovery phrase stays either way, because Bee, Radicle and publisher keys come from it.

---

## 14. Changes after the review

Codex reviewed the first version on 2026-12-23. Its findings and my answers are on [pull request #78](https://github.com/solardev-xyz/freedom-browser-ios/pull/78). None of the eight decisions changed. What did:

- **The import can be interrupted anywhere** and continues, instead of relying on a marker at the end.
- **Every wallet gets a backup copy of its own,** because an old build on another device can overwrite the shared one.
- **The nodes' identities move first,** and don't depend on the wallet.
- **Permissions are not the list of what to import:** feeds, storage claims, payments and published sites each move on their own.
- **M2 and M3 switch over together,** and the core sends nothing before C8.
- **The phrase never passes through Swift** during create, restore and import.
- **An ended engine can't write late:** its threads keep the profile's lock.

---

## 15. What was built

Where the plan above left something open, or turned out differently. The core's designs are the reference for its side; this lists what the app does with them.

| Core design | What it settles |
|---|---|
| 0018 | the engine as a library in the app's process |
| 0019 | the phone's wallet: made, opened, recovered, copied to iCloud Keychain, deleted. The engine talks to the Keychain itself, so freedom-mobile-ffi needs no key store of its own (F3) |
| 0020 | the keys of the Swarm and Radicle nodes |
| 0021 | what the old app left, and how it is taken over. The engine does the import, not a separate importer (F4) |
| 0022 | sending payments |
| 0023 | the phone as signer for a paired computer |

### The wallet

- **A copy in iCloud Keychain is never deleted automatically.** Deleting the wallet leaves it. Deleting the copy is a question of its own, because it affects every device.
- **The app asks for Face ID by itself** where iOS wouldn't: before a wallet is restored from a copy, before a copy or a discarded wallet is deleted, and where the wallet's key opens without a prompt although the phone has a passcode by now. It never starts a prompt while it is in the background.
- **An old wallet that iCloud brings late is offered among the backups.** On a new phone, what the app before the engine kept in iCloud Keychain can arrive after the first start. It can be opened from there, also for a wallet whose key is lost, and it can be deleted there, with a question of its own. The one on the device goes by itself, but only once a later start has opened the new wallet.
- **After an answer that never came,** the app reads the state again and shows what is there, instead of guessing.

### Page requests

- **One bridge per tab** serves `window.ethereum`, `window.swarm` and `window.radicle`. A page says nothing about itself that is believed. What counts is the address of the last document WebKit has committed, only in the main frame, and only if WebKit gives that document the same origin.
- **The page scripts are thin.** They write JavaScript's values out in the core's typed form (Swarm) or as JSON, and read the answers back. They have no timers: a time limit runs in the app and stands still while the user is looking at a question.
- **One question at a time per tab.** The app's own questions wait for their turn. The engine's answer `-32002` if one is open, as on desktop.
- **A sheet that is swiped away is a "no".** A question goes away with its page.
- **Connecting needs no unlock.** The user picks which account the site gets.
- **"Don't ask again for signatures"** exists on iOS now, for 30 days, as on desktop.
- **A fee far above the usual** needs a second confirmation. A payment whose fee isn't known can't be approved.
- **Bytes and BigInt in `window.ethereum` parameters** are refused (`-32602`): JSON would turn them into something else.
- **Until the old app's data is taken over,** sites are told "Open your wallet in the app once, then try again".

### `window.swarm`

- **The engine makes the requests to the node** and checks them. The app passes them on, and checks only that each one has a form the design knows.
- **Uploads are streamed to the node,** from the page's bytes or from disk.
- **`publishFiles` takes bytes only.** Base64 text is refused, as on desktop.
- **A page's answers stop with the page.** A document's permission key can't change without a new document on iOS, so desktop's repeated name checks reduce to "is this document still shown?".
- **An open wallet is needed** for a storage purchase, the owner of the storage and a sign-in, and for signed chunks where there is a wallet. The user is asked to unlock first.

### The user's own uploads

- They go through the engine too, which also keeps the list. Files are read while they are sent, so the 100 MB limit is gone.
- What can't be sent at all (an empty folder, a file that can't be read) isn't written into the list. Desktop writes it down as failed.
- `.DS_Store` files are left out.

### `window.radicle`

Its dispatcher stays in Swift until desktop's is in the core. The permissions are the core's, and the rules are desktop's:

- **Each issue, comment or change of state is shown before it is published,** exactly as it will be signed. Today one permission covers all of them.
- **"Always allow"** exists, and the core counts: 5 in a row, then one every 30 seconds, at most 50 in 24 hours. Beyond that the user is asked again, and can take the rule back from there.
- **Seeding and to stop seeding both ask.** Today only seeding does, and it can be allowed for good; that goes, as on desktop.
- **Syncing is only for repositories the user seeds.** For any other it would be a way to seed without a question.
- **Pages don't see the node's own error texts,** which can name folders on the phone.
- **Kept from today's app:** the 500 MB limit, checked before the user is asked, and the answer `integration-disabled` when the node is switched off.

### The two nodes

- **The engine starts them** with the wallet's keys, which it keeps: they neither pass through Swift nor lie in a file any more. Only an identity a node has made for itself is still in the node's own folder. Both start with the app, also while the wallet is locked. After an update they wait until the wallet has been opened once.
- **An identity with something on it is never put out of reach unasked.** Where the Swarm node has money, a chequebook or storage under an identity of its own, or can't say, it keeps that identity until the user agrees to the wallet's. The user can also stay with it. The same goes for a Radicle identity of another wallet.
- **Deleting a wallet stops both nodes first** and starts them again with their own identities.
- **A node's own address isn't shown.** Only the wallet's node can be paid to: any other identity goes once there is a wallet, and so would the money. Today's app offers it to be copied.
- **Node modes and the identity file are gone.** The app has no "light" mode to switch on, no password for a key file, and no restart after a wallet is made that could throw the node's old state away.

### Payments

- **A payment that waits is called one, not "sent".** What became of it stands below. If the engine ends before it has said how a payment went, the app says "Maybe sent" and offers no second try: the next engine finds the payment if it was signed.
- **The review shows the payment that will be signed,** and not what the form says by then.
- **"Remove from activity" is gone** (section 10): only the whole list can be cleared, and a payment that isn't final comes back into it.

### The switch

- **Deleted:** the vault, key derivation and signers, the router and the bridges, the permission stores and their "always allow" rules, the nonce tracker and gas oracle, the payment and upload histories, the feed, chunk, messaging, storage and manifest code of `window.swarm`, and their tests. Of the old models only what the import reads is left, in `Core/Wallet/OldModels/`.
- **The key of a site** comes from the engine alone (`CorePageKey`). The app has no parser of its own any more, so the two can't disagree.
- **Settings only take rules back.** They are made in a question. A site that has only answered a manifest and isn't connected is no longer listed.
- **"Poll Interval" is gone** from "Add chain". Only the old payment tracker used it. Its column stays in the stored model: without it, the app before the engine wouldn't start on this data any more.
- **Going back to the app before the engine** works, tried on the simulator: it starts, and has its own wallet if that was in iCloud Keychain. What the new version has made since isn't there.
- **Still there:** web3.swift, for hashes, addresses and token balances. Nothing signs with it. Replacing those few functions would drop it, and secp256k1 and SwiftNIO with it.

### Later

- Endpoints' chain IDs and address checks for gateways (section 10).
- web3.swift (above).
