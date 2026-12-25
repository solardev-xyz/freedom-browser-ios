# Ant chain transport through Freedom (iOS)

Port of desktop's `docs/ant-chain-bridge.md` / `ant-chain-bridge.js` (PR #419). Desktop runs `antd` as a process and hands it a loopback URL; iOS embeds `ant-ffi`, and ant v0.5.45 added a host callback for exactly that case (`ant_set_chain_transport`, ant #77). Freedom installs the callback, so the node's Gnosis reads and broadcasts go through the same chain-data router as the wallet (`docs/chain-data-router.md`) instead of the single pinned RPC in `BeeBootConfig`.

## Routing and authority

`AntChainBridge` (`Swarm/Node/AntChainBridge.swift`) receives a complete JSON-RPC request body from ant and returns a response body. Chain is fixed to Gnosis (100). The eight methods ant's chain module issues are allowed: the seven reads follow Gnosis's configured read policy (default Myotis → Colibri → RPC quorum → direct), `eth_sendRawTransaction` follows the broadcast policy and is accepted only for a transaction that is signed and carries chain id 100 (`SignedTransactionInspector`, legacy EIP-155 and typed 0x01–0x03). Anything else is answered with `-32601` / `-32600` / `-32602`.

Ant's reads are background work: `ChainDataRouter.Options.background` uses Myotis only when its single in-flight slot is idle and never queues for it, so the node's polling cannot push an interactive wallet or app read into queue-full fallback. Its log scans are routed differently (below).

## Log scans: the RPC quorum where it can verify, one server beyond it

Desktop freedom-browser #493 / #509 / #1148, for #484 and #596. Ant finds its batches and chequebook by scanning the node wallet's xBZZ `Transfer(from)` logs and re-reads everything it finds with verified reads. A log it never receives is the one failure it cannot detect: a missing chequebook transfer would make it deploy a second chequebook. So `AntChainBridge.logScanOptions` sends `eth_getLogs` to the RPC quorum first (`Options.sources`), with a 30 s budget (`Options.quorumTimeout`). Myotis serves no logs, and Colibri proves the logs it returns, not that none are missing.

Public Gnosis RPCs cap the span of one `eth_getLogs` differently. Measured 2026-12-23: `rpc.gnosischain.com` serves the whole history, `gnosis-rpc.publicnode.com` 10,000 blocks (its gateway refuses above 50,000 with `-32701`, the node behind it above 10,000 with `-32602`), `gnosis.drpc.org` 100 (HTTP 400). `LogRangeMemory` learns each endpoint's cap from the number its refusal names (`AntLogScanErrors.rangeCap`, whatever the code; a range refusal without a number bounds the span asked), in memory, for 30 minutes. An endpoint that hung, refused the connection or throttled sits out for 30 s. A scan asks the first k endpoints whose cap covers its span; after a failed round, another quorum that can serve the same span is asked straight away.

### The wallet scan's wide spans: one server's word, unverified

No quorum can verify a wallet's first scan (about 33 million blocks) or a catch-up after more than about 14 hours offline: only `rpc.gnosischain.com` serves such a span without a key. Window by window a first scan takes most of an hour. So where the direct tier follows the quorum in Gnosis's read order (the default), such a span takes one endpoint's word:

1. The quorum tries first and learns from the refusals. A member that answered is not asked again: its answer is used.
2. Once the caps are known, a wide span skips the quorum round and goes to the first endpoint whose cap covers it, with 30 s per endpoint.
3. If no endpoint serves it either, Ant gets `-32005 query exceeds max block range N` at once, N being the widest span one can, and halves its window towards it.

**A span a quorum has verified stays the quorum's.** Once m endpoints have answered a span that wide in this run (`LogRangeMemory.quorumHasServed`, counting quarantined ones), a failed quorum is refused and Ant retries: one endpoint leaving out a log cannot win against one that lists it. Right after a launch nothing has answered yet, so if the other endpoints are down at that moment, one endpoint can still settle a narrow span; two that disagree never let one decide.

**What is trusted.** Ant re-reads every batch and chequebook it finds, so an endpoint that adds a log cannot mislead it. One that leaves a log out can: publish setup could offer storage the wallet already owns, or a second chequebook could be deployed and the first one's deposit would have to be withdrawn by hand. Taking "One server" out of Gnosis's read order keeps every span verified, at the old speed.

Only the wallet scan (xBZZ, `topics` exactly `[Transfer, from]`: `AntChainBridge.isWalletScan`) may do this. Desktop allows it for every log scan; here the others stay quorum-only, window by window.

Until December 2026 Blockscout's transfer list was the second full-history source that let such a span be verified (#484). It has refused scripted clients with HTTP 403 since 2026-11-06, so it and its setting are gone. Nothing is sent to Blockscout any more.

### `unverifiedLogsRPC`: the postage contract's history

Ant also looks for batches another address paid for (ant #344), which takes every `BatchCreated` log of the postage contract: about 50,000 logs and 44 MB of JSON on the first run. iOS keeps giving Ant a direct source for that (`SwarmNode.unverifiedLogsRPC`, desktop does not): Ant reads it itself, so the answer never passes through this bridge, whose JSON handling runs on the main actor. A wrong or cut-short answer there costs only that discovery. Ant also falls back to this source for a wallet scan the bridge cannot serve in a few windows, reports `walletScan.state = confirming`, and re-reads the span through the bridge later.

`rpc.gnosis.gateway.fm` is not in the Gnosis seed. It is the same Tenderly account as `rpc.gnosischain.com`, so a quorum of the two would be one backend agreeing with itself.

Exhausted sources come back as a JSON-RPC error, never as a fabricated empty result and never as `-32000`: on the FFI transport that code means "coverage gap, replay against the pinned URL", which for a broadcast would be a second send. A genuine `-32000` from an endpoint (`nonce too low`, `already known`, …) is re-coded to `-32002` with its wording kept. Reverts keep code 3 and their `data`; insufficient funds is `-32003`; an uncertain Myotis broadcast is reported as such and never re-broadcast.

The callback returns `nil` (ant then uses the pinned URL) only when the body is not a string at all; every other failure is an authoritative error.

## Which error ant sees: one ranking rule

Ant's `scan_logs` halves its `eth_getLogs` window when the error text matches one of its broad needles (`range`, `limit`, `exceed`, `10000`, …) and aborts batch and chequebook recovery otherwise. `AntLogScanErrors` ranks every failed attempt (desktop's `rankLogScanError`), and the router's `ErrorKeeper` keeps the most useful one across tiers:

| Rank | Meaning | Effect |
| --- | --- | --- |
| request | a coded reply naming the query's size (block range, result count, response size) | ends the walk; reaches ant with code and text intact |
| timeout | a source or endpoint timeout | kept; a later one replaces an earlier one; worded `query timeout (…)` if ant would not recognise it |
| hint | any other coded reply matching ant's needles that names neither a throttle nor a lagging endpoint (EIP-1474 `limit exceeded`) | kept over endpoint failures, later endpoints still asked, reaches ant verbatim |
| endpoint | everything else: throttles, transport failures, a source that is not ready, an endpoint behind the head | never displaces a better error; a throttle that finally reaches ant is reworded `endpoint unavailable` so ant does not halve on it |

Only `eth_getLogs` is ranked; wallet and app reads are unchanged.

## The node's own transactions: the next number, and a purchase without a receipt

Ant buys storage with a chain of transactions (swap, `approve`, `createBatch`), asks for its `pending` count before each one and waits 60 s for each receipt. `AntSentTransactions` keeps what went out through the bridge since the app started, for two reasons.

**The next number.** Right after a transaction is mined, a server one block behind still answers with the number just used. Neither Myotis nor Colibri serves a `pending` count, so when the quorum disagrees, one server's answer decides. Myotis checks a number only against its own head, which trails too, so such a transaction goes out without an error and is never mined. So once a receipt has passed through the bridge, the sender's count is answered with at least that transaction's number plus one, for two minutes (`countFloorLifetime`). Only a mined transaction counts: one that was sent and lost would leave a gap nothing ever fills.

**The same transaction again.** Myotis reports success once a single peer took a transaction. If there is no receipt 15 s after sending (`resendAfter`, three blocks), the bridge sends the same signed bytes again through the public servers (`ChainDataRouter.rebroadcast`), and every 15 s from then on for as long as someone waits for it. That can't spend anything twice. Where the chain's broadcast order has no public server, it goes the way it went the first time.

**What became of it.** When a purchase fails, `StorageFundingController` asks `purchaseOutcome(since:)` before it offers another try. It looks at every transaction the attempt sent:

| Found | Outcome |
| --- | --- |
| a receipt with success for the purchase | bought: the plan's id is read from `BatchCreated` and connected (`ant_storage_connect_batch`), again and again until the node has it |
| everything was mined while Ant watched, or nothing was sent | Ant's own error stands, and the user can try again |
| not mined: another transaction of the node has its number, or the count has passed it and the servers have had no receipt for 60 s, or every server asked turns it down and none has it waiting | nothing was bought: the user can try again, from a fresh price |
| anything else, including servers that don't answer | open: the screen says so, looks again every 6 s and starts nothing |

A lost transaction is therefore never written off because of its age: a second purchase could be mined next to it. And a refusal isn't final: a purchase the servers turned down for its fee can still be mined from a peer of the light client when the fee falls. So the controller keeps the start of the first attempt that isn't settled, across further attempts and other plans, looks at everything sent since then again before it asks for money and before it buys, and connects what was bought meanwhile. The state is kept in memory only. After a restart, Ant's own scan finds a plan that was bought.

## Lifecycle and threading

`SwarmNode.chainTransport` is set once in `FreedomApp` and installed right after `ant_init`, before the chequebook step and `ant_start_gateway` (the gateway captures its chain wiring at start). The callback runs on ant's blocking pool, possibly concurrently, and blocks that thread on a main-actor task; `SwarmNode` calls into ant only from detached tasks, so neither side waits on the other. `ant_shutdown` drains in-flight callbacks before returning, and the retained context is released after it.

Since ant v0.5.51 (#98) `ant_start_gateway` runs antd's startup chain block itself in the background — persisted-batch verification, owned-batch rediscovery, chequebook adoption — so `SwarmNode.start` no longer calls `ant_deploy_chequebook` or `ant_storage_discover`. The app always passes the Gnosis RPC (no ultra-light mode), so this runs on every launch through the router: one `eth_blockNumber` and two xBZZ log scans filtered by the node address.

Errors forwarded to ant are sanitized (URLs replaced by `[url]`, control characters removed, 500 characters) because ant logs them. Nothing else about a request is logged; the node log line is `[Ant chain] <method> via <source>`.

## Validation

`AntChainBridgeTests`: routed read with id echo, allowlist and envelope validation, signed-Gnosis-only broadcast (typed and legacy), `-32000` re-coding, revert data pass-through, transport failure as error, the four ranks with the wording rules, quorum-only log scans with the wide budget, range-cap parsing, background admission never queueing behind Myotis, and the RLP inspector.

`AntSentTransactionsTests`, against a simulated chain and a node that takes the same steps as Ant: a purchase right after an approval while servers are behind, one the light client lost, one given up on while no server answered, every row of the table above, and the fields of legacy and typed transactions. `StorageFundingControllerTests`: no second purchase while the first is open, and a price that arrives for an earlier choice buys nothing.

`LogScanRoutingTests`, against the three RPCs as measured on 2026-12-23: a first wallet scan in one answer, a catch-up wider than the quorum serves, a verifiable span that stays verified while members disagree or are down, a lowered limit, every endpoint down, scans that only a quorum may answer, learned caps and the refusal Ant narrows to, cap expiry and cooldown.

Live check on the simulator: `log stream --predicate 'category == "AntChain" OR category == "ChainData"'` while the node starts — `eth_getLogs` / `eth_blockNumber` lines show `via myotis` / `colibri` / `quorum` / `direct`, and the node log shows "chain transport: routed through the app's chain-data router" followed by the batch discovery line.
