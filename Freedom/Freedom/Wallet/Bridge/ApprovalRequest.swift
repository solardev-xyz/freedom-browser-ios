import BigInt
import Foundation
import web3

/// Parked user decision while an approval sheet is visible. Same instance
/// reaches both the sheet (tap-to-decide) and the presenting Binding
/// (swipe-to-dismiss ⇒ implicit deny), so the resolver must be fire-once —
/// `CheckedContinuation.resume` double-dispatch is a precondition failure.
@MainActor
final class ApprovalResolver {
    private var continuation: CheckedContinuation<ApprovalRequest.Decision, Never>?

    init(_ continuation: CheckedContinuation<ApprovalRequest.Decision, Never>) {
        self.continuation = continuation
    }

    func resolve(_ decision: ApprovalRequest.Decision) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: decision)
    }
}

@MainActor
struct ApprovalRequest: Identifiable {
    enum Kind {
        case connect
        case personalSign(PersonalSignCoder.Preview)
        case typedData(TypedData)
        case sendTransaction(SendTransactionDetails)
        case switchChain(SwitchChainDetails)
        /// `swarm_requestAccess` — same per-origin connection-grant
        /// shape as `.connect` but a different sheet (no account
        /// derivation, no chain), and a different permission store.
        case swarmConnect
        /// `swarm_publishData` (and `swarm_publishFiles` at WP5.3) —
        /// per-call approval to upload N bytes through the user's bee
        /// node. Auto-approve toggle on the sheet writes back to
        /// `SwarmPermissionStore.autoApprovePublish`.
        case swarmPublish(SwarmPublishDetails)
        /// Per-call approval for feed-write access. The first grant
        /// for an origin includes the identity-mode picker and
        /// persists the choice on approve; subsequent grants only
        /// surface the auto-approve toggle (mode is locked).
        case swarmFeedAccess(SwarmFeedAccessDetails)
        /// Messaging tier (SWIP messaging extension) — first-use grant
        /// prompt, and per-send consent for `swarm_sendPss` /
        /// `swarm_sendGsoc` when auto-approve is off.
        case swarmMessaging(SwarmMessagingDetails)
        /// A bzz-hosted app's permission manifest declares capabilities
        /// the user hasn't acknowledged yet. The sheet settles the
        /// consent token on `SwarmManifestStore` itself (allow all /
        /// ask each time / deny) before resolving the continuation.
        case swarmManifest(SwarmManifestConsentDetails)
        /// Storage tier (SWIP storage extension): the storage grant, a
        /// batch's add, a sign-in, or only an unlock when the grant is
        /// held and the vault is locked.
        case swarmStorage(SwarmStorageDetails)
        /// `radicle_requestAccess` — per-origin connection grant to the
        /// embedded Radicle node.
        case radicleConnect
        /// `radicle_seed` — per-repo disk/bandwidth commitment. The
        /// sheet's auto-approve toggle writes back to
        /// `RadiclePermissionStore.autoApproveSeed`.
        case radicleSeed(rid: String)
        /// Radicle signing tier — identity disclosure + COB writes as
        /// the user's one Radicle identity. One grant covers the tier
        /// (forge UX, like an OAuth scope).
        case radicleSigning
    }

    enum Decision {
        case approved
        case denied
    }

    let id: UUID
    let origin: OriginIdentity
    let kind: Kind
    let resolver: ApprovalResolver

    func decide(_ decision: Decision) {
        resolver.resolve(decision)
    }
}

struct SendTransactionDetails {
    let to: EthereumAddress
    let valueWei: BigUInt
    let data: Data
    let quote: TransactionService.Quote
    let chain: Chain
    var recipientName: AddressName = .none
    var autoApproveOffer: AutoApproveOffer? = nil
    /// Whether an earlier one may still go through: this may be the same
    /// payment once more, so no rule approves it.
    var followsUncertain = false
}

/// Eligibility envelope for the `ApproveTxSheet` auto-approve toggle.
/// On approve+toggle-on the sheet hands this back to `AutoApproveStore`,
/// which keys the rule on the same fields.
struct AutoApproveOffer: Equatable {
    let origin: String
    let contract: EthereumAddress
    let selector: String
    let selectorLabel: String?
    let chainID: Int

    /// Eligibility: ≥4 data bytes, non-zero selector, `valueWei == 0`. A
    /// payable variant of an otherwise-trusted selector re-prompts —
    /// the user's prior consent didn't extend to "send funds along too".
    static func make(
        origin: String,
        to: EthereumAddress,
        valueWei: BigUInt,
        data: Data,
        chainID: Int
    ) -> AutoApproveOffer? {
        guard valueWei == 0, let selector = selectorHex(from: data) else { return nil }
        return AutoApproveOffer(
            origin: origin,
            contract: to,
            selector: selector,
            selectorLabel: ERC20Selectors.label(for: selector),
            chainID: chainID
        )
    }

    static func selectorHex(from data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let head = Data(data.prefix(4))
        guard !head.allSatisfy({ $0 == 0 }) else { return nil }
        return head.web3.hexString
    }
}

/// Payload for `wallet_switchEthereumChain`. Both chains resolved against
/// `ChainStore` before the sheet shows; unknown chains short-circuit
/// with EIP-3326's `4902` before reaching the sheet.
struct SwitchChainDetails {
    let from: Chain
    let to: Chain
}

/// Per-call metadata for feed-write / signing approvals. The sheet
/// writes the picked identity mode + auto-approve flag to the
/// relevant stores via `@Environment` before resolving the
/// continuation.
struct SwarmFeedAccessDetails: Equatable {
    /// What the dapp asked for — drives the sheet's copy. Both scopes
    /// share one permission tier (the SWIP's "feed permission tier"):
    /// the same `SwarmFeedIdentity` grant and the same auto-approve
    /// flag cover named-feed writes, raw SOC writes, and identity
    /// disclosure.
    enum Scope: Equatable {
        /// `swarm_createFeed` / `_updateFeed` / `_writeFeedEntry` —
        /// name already validated against `SwarmRouter.isValidFeedName`.
        case feed(name: String)
        /// `swarm_writeSingleOwnerChunk` / `swarm_getSigningIdentity` —
        /// signing without a named feed (raw SOC write or publisher-
        /// identity disclosure).
        case signing
        /// `swarm_getEncryptionKey` (`keyCount` nil) /
        /// `swarm_deriveSharedSecrets` (with how many keys): the site's
        /// encryption key, in the signing tier. SWIP: the prompt SHOULD name
        /// the encryption key, as distinct from the publisher identity.
        case encryptionKey(keyCount: Int?)
    }

    let scope: Scope
    /// `true` iff no `SwarmFeedIdentity` row exists for this origin —
    /// drives the identity-mode picker's visibility.
    let isFirstGrant: Bool
}

/// What a storage-tier sheet asks (SWIP storage extension).
struct SwarmStorageDetails: Equatable {
    enum Operation: Equatable {
        /// The first storage-tier call: the storage grant.
        case grant
        /// `swarm_addBatch`, as checked against the chain and the node.
        case add(SwarmStorageService.AddDescription)
        /// `swarm_signIn` for `domain`.
        case signIn(domain: String)
        /// The grant is held but the vault is locked: unlock, then go on.
        case unlock
    }

    let operation: Operation
    /// The call needs no consent once the vault is unlocked (a sign-in
    /// or re-add under storage auto-approve): the sheet resolves itself
    /// after the unlock.
    var approvesOnUnlock = false
}

/// Per-call metadata for the messaging tier. One sheet covers both the
/// first-use grant (identity disclosure + receive-pipeline warning) and
/// per-send consent; `isFirstGrant` approval writes the tier grant, so
/// a first send needs only one sheet (grant + this send together).
struct SwarmMessagingDetails: Equatable {
    /// Which method asked — drives the sheet copy.
    enum Operation: Equatable {
        /// `swarm_getMessagingIdentity` — disclosure of the stable
        /// messaging key.
        case identity
        /// `swarm_subscribe` — opens a bandwidth-consuming pipeline.
        case subscribe(topic: String)
        /// `swarm_sendPss` / `swarm_sendGsoc` — consumes a stamp.
        case send(kind: SendKind, topic: String, sizeBytes: Int)
    }

    enum SendKind: String, Equatable {
        case pss
        case gsoc
    }

    let operation: Operation
    /// `true` iff the messaging-tier grant doesn't exist yet — the
    /// sheet shows the identity/bandwidth grant copy and approval
    /// persists the grant.
    let isFirstGrant: Bool
}

/// Per-call metadata for `swarm_publishData` and `swarm_publishFiles`.
/// The raw bytes never reach the sheet — the bridge keeps the data in
/// its handler's local scope and uploads it after the user approves
/// (or auto-approve fires). Only the user-visible summary lives here.
/// Consent for a manifest diff: the model the sheet renders plus the
/// opaque, short-lived token `SwarmManifestStore.decide` needs.
struct SwarmManifestConsentDetails: Equatable {
    let token: String
    let model: SwarmManifestConsentModel
}

struct SwarmPublishDetails: Equatable {
    /// Total bytes the dapp wants to upload (data payload, or sum of
    /// all file `bytes` fields in files mode).
    let sizeBytes: Int
    let mode: Mode

    /// Discriminates the upload modes — `data` carries an optional
    /// caller-supplied `name`; `files` carries the path list and an
    /// optional `indexDocument`; `chunk` is a single raw
    /// content-addressed chunk (`swarm_publishChunk`, ≤ 4 KB). Same
    /// `ApprovalRequest` kind (`.swarmPublish`) covers all three, per
    /// desktop's `showSwarmPublishApproval(params)` shape.
    enum Mode: Equatable {
        case data(contentType: String, name: String?)
        case files(paths: [String], indexDocument: String?)
        case chunk
    }
}
