# Swarm permission manifests

What freedom-core reads of a site's manifest and does with it (its design 0015); the app fetches the file and shows the question. Lets a Swarm-hosted app declare up front which `window.swarm` capabilities it needs, so the user answers one sheet instead of a prompt per action.

## The manifest

Served at the app's root: `bzz://<host>/swarm-manifest.json`, or `freedom-manifest.json` where there is none (`<host>` is the content reference or the ENS name the page is loaded from). At most 8 KB. Exact keys only — an unknown field anywhere makes the manifest invalid.

```json
{
  "schema": "swarm-manifest/1",
  "name": "Notes",
  "description": "Keep notes on Swarm.",
  "capabilities": {
    "swarm": {
      "publish":   { "why": "Save your notes to Swarm." },
      "feeds":     { "why": "Keep an index of your notes." },
      "signing":   { "why": "Sign notes with an app-scoped key." },
      "messaging": { "why": "Share notes with other people." }
    }
  }
}
```

| Field | Rule |
| --- | --- |
| `schema` | `swarm-manifest/1`, or `freedom-manifest/1` in a file of that name |
| `name` | 1–32 code points, no control / bidi characters |
| `description` | optional, ≤ 160 code points |
| `capabilities.swarm` | at least one of `publish`, `feeds`, `signing`, `messaging`, `storage` |
| `<capability>.why` | 1–140 code points; shown verbatim under the browser's own label |

Browser labels are fixed: *Publish content*, *Manage feeds*, *Sign Swarm content*, *Send and receive messages*, *Provide storage*.

## What each capability turns on

"Allow all" projects the declaration onto the grants the ordinary prompts read:

| Capability | What it turns on |
| --- | --- |
| `publish` | the connection, publishing without a question |
| `feeds` | the connection, an identity of the site's own, feeds without a question |
| `signing` | the connection, an identity of the site's own, signing without a question |
| `messaging` | the connection, messages, sending without a question |
| `storage` | the connection, the wallet's node address and storage bought for it |

## Lifecycle

- **Discovery** happens on `swarm_requestAccess` only. Other grant-touching methods refresh a manifest the browser already knows; the permission-free reads never look. One check per page load and origin.
- **Consent**: the sheet lists added capabilities (and removed ones), then *Allow all* / *Connect, but ask each time* / *Don't allow*. Two tabs of one app share one consent. A token lives 5 minutes and dies when the manifest or the record changes underneath it.
- **Ownership**: the record remembers which capability turned on which projection. Removing a capability from the manifest withdraws only what it owned; a grant the user already had is never touched; a grant the user changes by hand is detached from the manifest for good.
- **Absent / invalid** manifest for a known app: managed grants are pruned, identity metadata stays. **Transient** failure (transport, 5xx, stalled body): grants stay, the origin's methods fail with 4900 until the backoff (2 s, 10 s, 30 s, 60 s) elapses.
- **Settings → Swarm → App permissions**: per app, each capability with *Allowed by manifest* / *Individual approvals*, an *Ask each time* button, and *Disconnect*.

The records are the core's, in `swarm-manifest-grants.json`, with receipts of what each question showed.

## Testing on the simulator

Publish a directory containing `index.html` and `freedom-manifest.json` through the node (Publish sheet or `swarm_publishFiles`), open the `bzz://<ref>/` it returns, and call `window.swarm.request({ method: 'swarm_requestAccess' })` from the page. The manifest sheet replaces the connect sheet; a page without the file gets the connect sheet as before.
