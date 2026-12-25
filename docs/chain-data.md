# Chain data

Everything the app reads from a blockchain: wallet balances, gas and nonces, what a page asks through `window.ethereum`, the page a contract holds (`web3://`), and what the Swarm node needs from Gnosis.

**[freedom-core](https://github.com/solardev-xyz/freedom-core) does the reading**, with the same code as the desktop browser: the order of the sources, the quorum, fallbacks, slow routes, log scans, fee quotes and the decoding of `html()`. Its design document 0005 is the reference for all of that. This page is about what stays in the app: telling the core how each chain is set up, fetching what it asks for, and showing what it says. Names have a page of their own (`docs/ens-resolution.md`), and share the engine, the servers and Ethereum's settings.

## Pipeline

```
WalletRPC, GasOracle, RPCRouter, OnchainAppLoader, AntChainBridge
 → ChainAccess.read / fees / document                          CoreChain
     → CoreRuntime.run                                          opens the engine the first time
     → chain.configure, chain.availability                      only what the core doesn't know yet
     → chain.request / chain.fee_quote / chain.html
          ← shell.rpc        CoreHTTP                           one exchange with a configured server
          ← shell.verified   MyotisNode, ColibriProver          one proven read
 → ChainAnswer / ChainFees / ChainDocument                      or a ChainFailure

TransactionService, RPCRouter, AntChainBridge
 → ChainAccess.send                                             CoreChain
     → chain.broadcast
          ← shell.verified   MyotisNode                         the light client's peers
          ← shell.rpc        CoreHTTP                           one server after the other
 → SentTransaction                                              or a ChainFailure
```

- **`ChainAsk`** says who asks. A `page` waits for its answer, so a slow source gives way after two seconds and is passed over for a while. `isBackground` reads (Swarm's) never queue for the light client. `isSwarmLogScan` has rules of its own ([ant-chain-bridge.md](ant-chain-bridge.md)).
- **A change overtakes an answer.** Each configuration of a chain, and each time its light client comes or goes, raises a counter in the core. That it has caught up doesn't. An answer from before the last change is asked for again, once.
- **Sending** ends in one of three ways: a source took the transaction, all refused it (a `ChainFailure`), or nobody knows (`SentTransaction.isCertain` is false). Only what was surely not sent goes on to the next source. The core looks for the transaction on the chain before it gives up. After "nobody knows" the app keeps the nonce and the entry in the history, shows "Maybe sent", and watches for the receipt. The bytes of one request can reach more than one server, which does no harm: they are the same transaction.
- **It isn't cancelled** once it has begun. The user has approved it, so what became of it has to be known.

## Sources

| Source | What it is | Chains | Trust |
| --- | --- | --- | --- |
| `myotis` | the light client in the app | Ethereum, Gnosis | verified |
| `colibri` | a prover's answer with its proof | Ethereum, Gnosis | verified |
| `quorum` | M of K servers that agree | any | verified |
| `direct` | the first server that answers | any | the user's own server, or unverified |

- **What each can do** is the core's to know. Colibri runs no contract calls or gas estimates and looks for no logs. The app doesn't have it prove transactions by their hash either.
- **A quorum counts providers,** not addresses: two endpoints of one provider count once (`CoreEndpoints.providers`). It takes M different ones, two by default.
- **A contract that refuses a call** ends the read when the light client proves it, or M servers say the same. One server's word doesn't: the next source is asked. If none is left, its error is the answer all the same, and nothing in it says that it was one server's.
- **"Verified" by the quorum** means that M providers said the same. With the default M of 2 those are two companies that might both be wrong.
- **The light client** has eight operations at once, as the prover does. They can't be cancelled, so each counts until it ends.

`ChainAccessPolicy` is what the user has chosen for a chain: `readOrder`, `broadcastOrder`, `quorumK` / `quorumM` / `quorumTimeoutMs`, `proverURL`, `zkProof`. By default Ethereum and Gnosis read from `[myotis, colibri, quorum, direct]` and send by `[myotis, direct]`. Other chains read from `[quorum, direct]` and send by `[direct]`. K is 3, M is 2, and the quorum has five seconds. `sanitized(forChainID:)` drops what a chain can't use and never leaves it without a source. `ChainStore.policy(forChainID:)` hands it out. Ethereum's quorum and prover are in `SettingsStore`, since names use them too. `ChainSetup` puts it all together for the core.

## What the app must do right

- **Servers are named by references** (`CoreEndpoints.reference(to:)`), never by their URLs, which may hold an API key. A reference is only turned back into a URL while the current settings contain that server for that purpose. What was asked for before a change isn't sent any more, and the core is told so (`not_sent`).
- **`CoreHTTP.once`** asks a server once, sends no cookies or credentials, and follows a redirect on the same host only. An answer is at most 18 MiB. Those that wait to be written into a reply have 64 MiB together.
- **A failure says whether the server was reached.** The core needs to know that before it treats something as not sent.
- **`ColibriProver`** opens the files of a chain's prover once, for all who use it.
- **Prices.** What the core takes for the base fee may be a server's gas price less its tip. So `CoreChain.fees` reads the latest block's own, and `GasOracle` never offers less than 1.25 times that plus 1 gwei: a price that is too low would leave a transaction hanging.

## Errors

`ChainFailure` has a message that names no server, the JSON-RPC code and data where a node or contract gave them, and whether it was a timeout or a page that is too large or none at all. If no server ran a call, and one said why ("insufficient funds"), that is the message.

## Settings

Settings → **Chains** has a page for each chain: the order of the sources, each with a switch and its state, and behind each its options (Colibri's prover, the quorum's M of K and timeout, the servers for Direct RPC). Then the order for sending, and "Your RPCs" above "Public RPCs". `ChainRecord.defaultRPCURLs` holds the servers a chain came with, so that the user's own can be told from them.

## Observability

Category `ChainData`: `[chain-data] <method> on chain <id> failed: <message>`, and what became of a transaction that was sent.

## Differences from desktop

- Desktop takes the core's base fee as it is.
- Colibri isn't asked about transactions by their hash.
- There are no pages for providers that need a key (Alchemy, Infura, DRPC). Their URLs work as the user's own.

## Files

```
Freedom/Freedom/Core/
├── CoreRuntime.swift           — the engine, opened once for the app
├── CoreChain.swift             — ChainAccess: telling, asking, the wire format
├── ChainSetup.swift            — how each chain is set up
├── CoreShell.swift             — what the engine asks the app to do
├── CoreHTTP.swift              — one exchange with a server
├── CoreEndpoints.swift         — references, providers, generations
└── ColibriProver.swift
Freedom/Freedom/Wallet/RPC/
├── ChainAccess.swift           — the protocol, ChainAsk, ChainAnswer, ChainFailure
├── ChainAccessPolicy.swift     — ChainSource, the user's choices and the defaults
└── WalletRPC.swift             — typed reads for the wallet
Freedom/Freedom/Wallet/Chains/
├── ChainRecord.swift           — what is stored for a chain
└── ChainStore.swift            — the chains, their servers and choices
```

Tests: `CoreChainTests` (the real engine, with servers, light client and prover played by the test), `ChainReplayTests` (over 180 of freedom-core's recorded reads, through the app), `ChainSendTests` (the real engine sends), `ChainPolicyStoreTests`, `AntChainBridgeTests`.
