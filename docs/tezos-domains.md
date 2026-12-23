# Tezos Domains (`.tez`) website resolution

A `.tez` name typed into the address bar, followed from a link, or used as the host of an `ipfs://` / `ipns://` URL is resolved from the Tezos Domains mainnet registry, never through ENS.

freedom-core does it, with the same code as desktop (its design document 0004, Tezos Domains): three public nodes (`NameResolver.tezosServers`) must agree on the chain, on a block and on the name's record. Two that agree make it `verified`, one alone `unverified`, an even split is a conflict. The app fetches (`CoreHTTP.tezos`: no redirects) and shows. `NameResolver.resolveName` is the entry point for every name; the tab, the bzz / ipfs scheme handlers, the favicon store and the Swarm manifest fetcher use it through `ENSResolving`.

## Website records

`web:redirect_url` wins over `web:content_url`. A record may not lead to another dweb *name*, so a domain's owner can't build a loop.

| Record | Navigation |
| --- | --- |
| HTTP(S) redirect or content URL | The tab navigates to it directly; the page is ordinary web (no name trust). |
| `ipfs://<cid>[/base]`, `ipns://<key>[/base]` | Served **under the name**: the tab loads `ipfs://name.tez/…`, so the page's origin (permissions, wallet grants) stays `name.tez`; `IpfsSchemeHandler` resolves the host and puts the record's base path in front (`/ipfs/<cid>/base/page`). |

An `ipfs://name.tez/…` request for a name whose record is HTTP(S) gets the handler's error page (`TezosDomainsError.notContent`). `bzz://name.tez` cannot match (a Tezos record is never Swarm) and gets the codec-mismatch page.

## URL and origin rules

- `BrowserURL.tez(name:path:)`: a bare `name.tez[/path]`, `tez://name.tez/…` (the display form, like `ens://` for ENS), and any `ipfs://` / `ipns://` / `bzz://` / `http(s)://` URL whose host is a `.tez` name classify as a Tezos Domains name. `ens://name.tez` is deliberately not a name.
- `OriginIdentity`: `name.tez` keys bare (`scheme: .tez`), the same key for `tez://`, `ipfs://name.tez/…` and the bare form; wallet-eligible like ENS names.
- Back/Forward onto a `.tez`-backed entry re-verifies the name like ENS (desktop #86).
- Conflicts render in the existing ENS interstitial; Tezos groups carry a human-readable `value` (the URI or the claimed head / anchor) instead of contenthash bytes.

Not there, as on desktop: a setting for the nodes, addresses and reverse resolution.

## Validation

`TezosDomainsTests` for names, URLs and origins; `NamingReplayTests` for the lookups recorded for freedom-core.
