# Moving the iOS app onto freedom-core

**Status:** proposal, 2026-12-22, updated 2026-12-23. No migration code exists. All eight [decisions](#11-decisions) were made on 2026-12-23; work starts once the whole design is agreed. All of it goes to an [integration branch](#branches).

**Summary.** The app should embed freedom-core's own engine, the code desktop runs as `freedom-cored`, inside the app process behind one entry point in freedom-mobile-ffi. I tested this against the code: the engine builds for iOS, runs in-process on a simulator, produces the right addresses, and stops and restarts cleanly. It needs one refactor first, because today the engine exists only as a program and not as a library. Chain data and names should move first, because they hold no keys and everything else depends on them. The vault, all signing, `window.swarm` and the node identities then move together in one release, because a key can't live in two places. Page requests, approvals and sends follow. The biggest risk is not the crypto, which already matches desktop exactly. It is the backup: today's wallet is backed up only by iCloud Keychain, and users were never shown their recovery phrase. iCloud Keychain stays, which needs a written exception to two of the core's key-storage rules.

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

1. **A library form.** `freedom-cored` has only a program target (`core:crates/freedom-cored/Cargo.toml:17-19`). A new crate, `fc-engine`, takes everything except process start-up, parent watching, hardening, confinement and the desktop key-store helper. `freedom-cored` becomes a thin program over it.
2. **Fatal errors must stay inside the engine.** On desktop, a malformed host message ends the process, and it restarts (about 25 places in `core:crates/freedom-cored/src/serve.rs`). In-process, the engine must stop and be recreated instead, with the vault locked. The probe shows this works. A panic must not cross into Swift; the iOS build already unwinds (`ffi:Cargo.toml:96-98`), so it can be caught at the boundary.
3. **A hang can't be killed.** Desktop kills a stuck core (`desktop:core/core-deadlines.js:22-26`). In-process there is no such option, so the host shows an error and asks for an app restart. The engine's own deadlines have to be trusted.
4. **One SQLite for everything.** Ant, freedom-ipfs, Tor and the core each bring one. They must agree on a version.
5. **CI needs Apple's SDK.** The current mobile job type-checks libraries on Linux without an SDK (`core:.github/workflows/ci.yml:317-332`). The engine contains SQLite, so it needs a macOS job. That job can also run the tests, which is better than today.

### Shape

```
Swift app (host)                     FreedomMobile.xcframework (Rust)
  screens, approval sheets             freedom_core_open / _send / _close
  WKWebView bridge          frames     fc-engine  (dispatcher, vault, approvals,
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
| Address-only derivations in 16 places, e.g. `app:FreedomApp.swift:441` | `keys.addresses`, `accounts.list` | addresses become available while locked |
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
| `app:Swarm/Bridge/SwarmBridge.swift`, `SwarmRouter.swift`, `app:Swarm/Permissions/*`, `app:Swarm/Messaging/*` | `swarm.request`: `core:crates/fc-swarm-provider/src/machine/mod.rs:92-122`. All 27 methods are covered |
| `app:Radicle/Bridge/RadicleBridge.swift` | stays Swift: desktop's dispatcher is still JavaScript (`desktop:page/page-radicle.js`). Grants and rate limits move (`core:crates/fc-approval/src/stores/radicle.rs`) |
| `app:Wallet/Bridge/OriginIdentity.swift` | **gap:** the core has the rule only inside the Swarm provider (`core:crates/fc-swarm-provider/src/stores/origin.rs:22-170`), without `tez://` |
| Nonce, broadcast order and receipts: `app:Wallet/Transactions/*` | **gap:** still JavaScript on desktop, about 4,100 lines; the core's step for it, APR-6, is deferred (`0012:490`, `0012:963`) |
| `app:Wallet/Transactions/WalletTransactionHistoryStore.swift` | `payments.*` |

### Naming and chain data

| Swift today | Replaced by |
|---|---|
| `app:ENSResolver.swift`, `CCIPResolver.swift`, `ContenthashDecoder.swift`, `UniversalResolverABI`, `QuorumLeg`, `QuorumWave`, `AnchorCorroboration.swift`, `EthereumRPCPool.swift`, `MyotisENSClient` | `naming.*`: `core:crates/fc-naming` |
| `app:Tezos/*` | `naming.resolve_tezos` |
| `app:Wallet/RPC/ChainDataRouter.swift`, `ChainDataAdmission.swift`, `ChainDataSource.swift`, `QuorumChainTier.swift`, `LogScanRouting.swift` | `chain.*`: `core:crates/fc-chain` |
| `app:Wallet/Transactions/GasOracle.swift` | `chain.fee_quote`, `chain.fee_reference` |
| `app:Onchain/OnchainAppLoader.swift` | loading and trust: `chain.html` (`0006:158-202`). The page handler and gate stay |

About 6,500 to 7,000 lines of naming and chain code can go (my estimate from the file list).

**Stays in Swift:** all screens, tabs, history, bookmarks, ad blocking, camera and location permissions, the token list, Chainlist and custom chains, trust icons and warning pages, `rad://` and `bzz://` page handlers, Myotis checkpoint recovery, and the envelope around Ant's chain requests.

---

## 4. Where behavior differs, and who wins

Desktop is the reference. "Core" below means the app changes.

| Topic | App today | Core | Wins, and why |
|---|---|---|---|
| **Vault file** | random key and blob in the Keychain, no password | `identity-vault.json` with a password, 900,000 PBKDF2 rounds | **Core.** iOS uses desktop's Quick Setup: a random password nobody sees, opened by Face ID (`0013:106-120`) |
| **Derivation** | seven paths | the same | no difference |
| **Name order** | Myotis, Colibri, quorum, direct | Myotis, quorum, direct (`0004:165`, `0004:296`) | **Core.** It doesn't accept Colibri's contract calls as proof (`0014:145-154`) |
| **Name quorum (M of K)** | 2 of 3, random order, only errors start a second wave | 2 of 3, one vote per provider, a lone answer also starts one (`0004:178`, `0004:248-257`) | **Core.** Two addresses of one provider no longer count twice |
| **Quorum not possible** | lookup fails | one source answers, labelled unverified (`0004:244-246`) | **Core.** The app's "unverified" warning page then shows |
| **Myotis time limit for names** | 5 s, then the next source | up to 120 s (`0004:130-132`) | **App.** The host may answer "timeout" at 5 s without a core change (`0004:128`) |
| **Agreed contract errors** | M equal errors are a verified answer (`app:Wallet/RPC/QuorumChainTier.swift:6-13`) | each error is a failed source (`0005:382`) | **App.** Pages need the error data. Already an open question in the core (`0005:1267`) |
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

Switching the active wallet no longer touches connected sites. It lands in M3, with the grants.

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
| **Light clients** | Swift answers `shell.verified` from Myotis and Colibri. Four Myotis calls need wrappers (code, storage, call, estimate); the library already exports them |
| **RPC configuration** | Swift sends endpoints as references, never addresses, with a number per provider and a chain-ID check first (`0005:295-326`) |
| **Clock, randomness** | the core's own: they work on iOS as they are |
| **Page context** | origin, frame, a per-app document counter and a per-document value. All available from WKWebView; three are new in the app |
| **Approval sheets** | today's sheets, plus: an account picker when connecting, the wallet's name when signing and sending, a typed-data hash with chain warnings, a fee warning to confirm, a "no estimate" state, and "Always allow" for signatures |

---

## 6. Lifecycle

| Event | Proposal |
|---|---|
| App goes to the background | the core is told (`host.lifecycle`, new). After 5 minutes away it locks on return, as today. The rule sits in the core, so Android gets it too |
| Suspension | no code runs, so keys stay in memory until the app returns. **Same as today.** Desktop has the same open question (`0001:638`) |
| Return | the core checks both lock clocks before it answers anything |
| Requests in flight | the connections are dead; they fail and pages get an error. A sent transaction stays "uncertain" until checked, never resent |
| iOS ends the app | the engine starts locked. Prompts are gone |
| File locks | the engine holds a file lock while it runs (`core:crates/freedom-cored/src/gate.rs:7`). iOS can end a suspended app that holds one. Reports concern folders shared between apps, which this app doesn't use ([1](https://developer.apple.com/forums/thread/655225), [2](https://inessential.com/2020/02/13/how_we_fixed_the_dreaded_0xdead10cc_cras)). **Must be checked on a device** |
| Page navigates or tab closes | every open prompt is answered `closed`, and the core refuses to act for a page that is gone (`core:crates/fc-eip1193/src/prompt.rs:251-284`) |

---

## 7. Existing installs

### What exists

| Item | Where | Note |
|---|---|---|
| Phrase, encrypted | Keychain, service `com.freedom.wallet`, `blob` (`app:Wallet/Vault/VaultCrypto.swift:47-54`) | normally **synced through iCloud Keychain** |
| Its key | same service, `dek` | synced alongside it |
| Bee node key | `Documents/swarm/identity.json` (`Packages/SwarmKit/Sources/SwarmKit/SwarmNode.swift:241-289`) | |
| Radicle key | Keychain, `freedom.radicle` | this device only |
| Wallet names, active wallet | UserDefaults (`app:Wallet/WalletDefaults.swift:8-12`) | |
| Site permissions, feeds, storage claims, history | SwiftData and JSON files | feed identities must map exactly, or a feed changes owner |

### The iCloud backup stays (D1, decided 2026-12-23)

- iCloud Keychain is the only backup most users have. Setup never shows the phrase (`app:Wallet/UI/VaultCreateView.swift:4-7`).
- The core's vault is a file plus a key that stays on one device. It doesn't come back after deleting the app or moving to a new phone. So the core needs a backup beside it.
- Deleting a synced item deletes it on **all** the user's devices. Apple's own header says so (`SecItem.h`, on `kSecAttrSynchronizable`). An iPad still on the old build would lose its wallet.

**How it works**

- The core's vault is what the app uses. The iCloud copy is read only to restore, never to sign.
- Encryption as today: the phrase under a random 32-byte key (AES-GCM), both in iCloud Keychain. Rust reads and writes them; Swift never sees the phrase.
- Copies made by the old app stay exactly as they are and count as the backup. Nothing is rewritten, so old builds on other devices keep working.
- New wallets get a copy under a name of their own. Today every wallet uses the same item names and a write replaces what is there (`app:Wallet/Vault/KeychainItem.swift:43-59`). A wallet made on a new phone before the old copy has arrived could replace it (inferred, not tested).
- A restore asks for Face ID or the passcode first, as today. That check is made by the app, because iCloud Keychain doesn't sync items that carry their own (`app:Wallet/Vault/KeychainItem.swift:17-21`).
- Without a device passcode there is no iCloud copy, as today.
- Wiping a wallet also deletes its iCloud copy, with today's warning about other devices.

**What the core must allow.** Two rules in its AGENTS.md (rule 4) forbid this: key-store items hold wrapping keys only, and a secret is never stored next to the thing it protects. The exception covers this one backup, on Apple's mobile platforms only (C4). Its cost: whoever gets into a user's iCloud Keychain gets the wallet. That is already so today.

**Known gap:** the app shows "iCloud Keychain backup" whenever the phone has a passcode (`app:Wallet/Vault/VaultCrypto.swift:107-121`). It never checks that iCloud Keychain is on. Hence the optional reminder to write down the phrase.

### Proposal

1. **When:** at the first unlock in the new build, with one Face ID prompt.
2. **Who:** a small importer in Rust, in freedom-mobile-ffi. It reads the Keychain, decrypts, and calls the core's `vault.import`. Swift sees only addresses.
3. **Password:** the core makes it (new; desktop's host makes it today, `desktop:quick-unlock.js:346`), so it never exists in Swift.
4. **Verify,** all of:
   - the engine restarts, opens the new vault with Face ID, and derives addresses again;
   - they equal the addresses derived from the old phrase, read a second time;
   - they agree with addresses the old app recorded: the Bee node, site permissions, sent transactions. This is the independent check.
5. **On any mismatch or unreadable item:** stop, change nothing, keep the old copy, tell the user. "Not found" and "can't read" are different answers; today's code mixes them (`app:Wallet/Vault/VaultCrypto.swift:59-63`).
6. **Afterwards:**
   - *device-only wallets:* the old copy is deleted after the check;
   - *synced wallets:* the old copy stays, as the backup.
7. **No second import.** A marker in the new folder prevents it. On a new phone, onboarding offers "Restore from iCloud" when a copy is there, and checks again before it creates a new wallet.
8. **Other data:** `accounts.import` for wallets, plus a one-time `grants.import` (new) for connections, Swarm permissions, feed identities and storage claims. Auto-approve rules are not imported.
9. **Trap:** a missing `BeePassword` Keychain item makes the app wipe the Swarm folder (`app:FreedomApp.swift:703-712`). That check must go in the same change as the item.

The old Swift vault code is deleted in this release. The reader for the old copies remains, because they are the backup.

---

## 8. Changes to freedom-core

Each needs its design amendment merged first, then the code. Every pull request gets the cross-model review, and `cargo deny check` must pass.

| # | Design change | Contents | Desktop sees it? |
|---|---|---|---|
| **C1** | new `0018: the engine on mobile`; amends 0001 | `fc-engine` crate; injected transport, key store and log; stop and recreate; `host.lifecycle`; macOS and Android CI jobs | no |
| **C2** | 0004 | the core runs the whole Myotis name lookup. Today the host does part of it (`0004:119`, `desktop:ens/myotis-resolver.js:50-102`). Removes "no mobile driver" (`0004:36`) | **yes:** desktop deletes that file |
| **C3** | 0005, 0003 | agreed contract errors count as verified; a named error when sources disagree on a block; removes "no mobile driver" (`0005:46`) | **yes** |
| **C4** | 0013 | Apple key store in Rust; password made by the core; the iCloud backup, with its exception to rule 4 in AGENTS.md; deleting a vault with Face ID (`vault.delete` needs a password today, `core:crates/freedom-cored/src/vault.rs:2779`); `grants.import`; hidden wallets and order | small additions |
| **C5** | 0008, and rule 3 in AGENTS.md | in-process hand-over of the Bee and Radicle keys, Rust to Rust, never over the protocol; on phones, both nodes may start before the first unlock (D4) | no: Radicle still waits for the unlock there |
| **C6** | 0012 | a remote-signer session for OpenLV: never stored, never auto-approved; refuse a send whose `chainId` isn't the selected network | the refusal, **yes** |
| **C7** | 0011, 0012 | one shared function for a page's permission key, with vectors, including `tez://` | **yes:** desktop can drop its copy |
| **C8** | new design for **APR-6** | nonce, order of saving and sending, broadcast, resend, finality | **yes:** replaces about 4,100 lines there |
| **C9** | 0002 | allow `:` in the type names of typed data; Hyperliquid signs `HyperliquidTransaction:Withdraw`. Needed before M2 | **yes:** such signatures work again |

**freedom-mobile-ffi:** F1 one SQLite version; F2 link `fc-engine` and add the three C functions; F3 the Apple key store and the iCloud backup; F4 the importer; F5 start Ant and Radicle with keys from the engine.

---

## 9. Milestones

**The order is decided (D2).** It differs from the brief, which put the vault first. Two facts force it:

- The core's page requests read the chain for estimates and fees (`core:crates/freedom-cored/src/chain.rs:90-114`), so chain data can't come last.
- When the vault moves, Swift has no keys left. Everything that signs has to move in the same release, including `window.swarm`, the node identities and OpenLV. "Vault first, signing later" would need a key export in between, which the rules forbid.

### Branches

As on desktop, where `integration/rust-core` plays this role:

- **`integration/freedom-core`** in this repo takes every pull request of the move. `main` stays the public TestFlight version.
- **Bug fixes** go to `main` first. `main` is then merged into the integration branch, after every fix and at least weekly, so the two don't drift apart.
- **A fix in code the integration branch has already replaced** is made twice: in Swift on `main`, and in the core if the core has the same bug.
- **freedom-mobile-ffi** needs an integration branch too, because `main` may still need small library updates. The app pins an exact release and checksum (`Packages/SwarmKit/Package.swift:37-40`), so a release for one branch never reaches the other.
- **freedom-core** changes go to its own `main`, under its own rules.
- **CI** runs on pull requests to any branch, and on pushes to `main` and the integration branch (`.github/workflows/ci.yml:26-30`).
- **On a phone** both versions share one app ID, so only one can be installed. For everyday testing, integration builds get an ID of their own, without the default-browser entitlement, which Apple granted for the real ID only. The wallet import can only be tested under the real ID.
- **At the end** the integration branch merges into `main` and ships as one new version. M1 holds no keys, so it could ship earlier if that turns out to be useful.

### M0. Foundations

C1, F1, F2. Nothing changes for users.

- **SQLite:** Ant goes from rusqlite 0.39 to 0.41, and Tor's crates (arti) go to 0.49. freedom-ipfs is already there in newer versions.
- **Proof:** the core's integration tests run in-process on an iOS simulator in CI. This is the strongest parity proof available, because it runs desktop's scenarios against the code iOS links (`core:crates/freedom-cored/tests/common/mod.rs`).
- **Proof:** the device checks in [section 12](#12-what-needs-a-real-device). They decide details of M2, so they come now.

### M1. Chain data and names

C2, C3 and the Swift adapters. No keys involved, and the largest deletion.

- **Users get:** honest trust labels, names that need two providers, code and storage reads proven by Myotis.
- **Proof:** `chain-replay.json` (345 scenarios) and `naming-replay.json` (202) replayed through the real Swift adapters, as desktop does.
- **Deleted:** the naming and chain files in section 3, with tests converted.

### M2. The wallet's keys

C4, C5, C6, C7, F3, F4, F5. One release, built as several pull requests on an integration branch.

- **Moves:** vault, its iCloud backup, derivation, accounts, all signing, `window.swarm`, Bee and Radicle keys, OpenLV signing, and the import.
- **Rule for the app:** every signature uses an approval token (`approval.issue`), even where the core would accept the host's word (`0012:174`).
- **Stays for now:** the app's nonce and send order, unchanged, with the core signing and broadcasting.
- **Proof:** `keys.json`, `identity-formats.json`, `signing.json`, `stores.json` and `swarm-grammar.json` pass in-process; an import test for each kind of old vault; two-device iCloud tests, including restore on a new phone and a second wallet that must not replace the first one's copy; the Bee overlay address and storage batches survive.
- **Deleted:** the vault, HD keys, signers and Swarm bridge logic. web3.swift goes too, if nothing else needs it.

### M3. Page requests, approvals and sends

C8, then EIP-1193 dispatch, grants, auto-approve, sends.

- **Proof:** `eip1193.json` and `approvals.json` end to end; negative tests that cross answers between prompts and pages; a send interrupted at every step never pays twice.
- **Deleted:** the router, the approval model, the permission stores, the nonce tracker.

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
| Importing existing grants and feeds | **core** (C4) | a wrong mapping changes a feed's owner |
| Agreed contract errors | **core** (C3) | trust decision; desktop gains too |
| Named error when sources disagree on a block | **core** (C3) | a security signal |
| Permission key for `tez://`, shared | **core** (C7) | it feeds key derivation |
| Typed data with `:` in a type name | **core** (C9) | the core refuses it (`core:crates/fc-evm/src/eip712.rs:116-125`, tested), so Hyperliquid withdrawals can't be signed; ethers and today's iOS app sign them |
| Hidden wallets, order | **core** (C4) | a freed index would be handed out again (`core:crates/fc-wallet-state/src/vault_meta.rs:1322-1344`) |
| Blockscout as a second log source | **drop** | it has refused apps since 2026-11-06; desktop and the core removed it ([D6](#11-decisions)) |
| iCloud backup of the wallet | **core** (C4), stored through freedom-mobile-ffi | the phrase must not pass through Swift |
| `rad://` pages, error pages, trust icons | **iOS only** | display and node access |
| Deleting one history row | **drop** | desktop only clears all (`0013:427`) |

### iOS lacks something the core expects

Provider numbers and chain-ID checks for endpoints; a connect-time address check for gateways; document counters; the new sheet states in section 5; a separate Colibri store for private tabs; per-write prompts for Radicle (one grant covers all writes today, `app:Radicle/Bridge/RadicleBridge.swift:306-324`).

---

## 11. Decisions

In the order they block work.

| # | Question | Recommendation |
|---|---|---|
| **D1** | Does iCloud Keychain stay as the wallet's backup? | **Decided 2026-12-23: yes, for now.** See [section 7](#the-icloud-backup-stays-d1-decided-2026-12-23) and [section 13](#13-later-secure-enclave-and-passkeys) |
| **D2** | Accept the changed order: chain data and names first, then all keys in one release? | **Decided 2026-12-23: yes.** |
| **D3** | Move nonce and broadcast (APR-6) into the core before iOS page sends? | **Accepted 2026-12-23: yes.** Otherwise I'd port desktop's JavaScript to Swift and throw it away later |
| **D4** | May Swarm and Radicle start before the first unlock, from keys sealed on the device? | **Decided 2026-12-23: yes, as today.** Otherwise `bzz://` and `rad://` pages would wait for Face ID after every app start. The two node keys are stored for this phone only and open without a prompt; wallet keys still need Face ID. Desktop's Bee already works this way. For Radicle, desktop's rule (`0008:905-916`) stays on desktop, and the design gets an exception for phones (C5) |
| **D5** | May the core take over the Myotis name lookup, changing desktop too? | **Decided 2026-12-23: yes.** Otherwise Swift keeps a second resolver. On desktop, users see no difference: a step that runs in JavaScript today moves into the core, and `desktop:ens/myotis-resolver.js` is deleted |
| **D6** | Keep Blockscout as a second check for the Swarm wallet scan? | **No** (corrected 2026-12-23; I first recommended keeping it). It answers apps with a bot challenge (HTTP 403, checked 2026-12-23). The core already has desktop's replacement: the quorum first, then one server for a span no quorum can serve (`0005:1228-1230`). Ant re-reads every batch and chequebook that server names, so it can hide one but not invent one |
| **D7** | One account per site, chosen at connect, instead of all sites following the active wallet? | **Decided 2026-12-23: yes, as on desktop.** Otherwise every connected site learns the new address and can link the two wallets. See [section 4](#one-wallet-per-site-d7-decided-2026-12-23) |
| **D8** | Allow the wallet on `ipfs://`, `ipns://` and `rad://` pages opened by their raw address? Pages opened by name (`.eth`, `.tez`) and `bzz://` pages already have it. The same check decides about `window.radicle` | **Decided 2026-12-23: yes, as on desktop.** The user still approves each site. It lands in M3. Plain `http://` stays refused on iOS until both apps decide together, because anyone on the network can change such a page |

**Defaults I'll use unless you object:** auto-approve rules aren't imported; no prompt for changing chain; the 5-minute background lock stays; hidden wallets and order move into the core; hiding a wallet disconnects its sites; phones without a passcode keep working without a prompt, as today, with a warning; new and existing users get an optional reminder to write down the recovery phrase.

---

## 12. What needs a real device

| Question | Decides |
|---|---|
| Do Keychain items survive deleting the app, and what does a restore to a new phone bring back? Apple calls the first undocumented ([1](https://developer.apple.com/forums/thread/36442), [2](https://developer.apple.com/forums/thread/72271)) | the import (M2) |
| Does deleting on one device remove the wallet from a second one on the old build? Can a new wallet replace an older iCloud copy? | the backup (M2) |
| Does iOS end the app for the engine's file lock during suspension? | C1 |
| How long do 900,000 PBKDF2 rounds take on the oldest supported iPhone? | the unlock screen |
| Does the Secure Enclave path work from Rust with one Face ID prompt? | F3 |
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
