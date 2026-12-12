import BigInt
import Foundation

/// The node and chain side of the SWIP storage extension: who owns the
/// storage, what a batch on chain looks like, whether the node may take
/// it, adopting it, and its status. Every call that can fail throws a
/// `SwarmStorage.Failure` carrying the page's error. Port of desktop's
/// `storage-service.js`; the closures keep it testable without a node.
@MainActor
struct SwarmStorageService {
    /// Ant's `GET /addresses` → the Ethereum address it stamps with.
    var nodeAddress: @MainActor () async throws -> String
    /// Ant's `GET /health`.
    var health: @MainActor () async throws -> [String: Any]
    /// Ant's raw `GET /stamps` entries.
    var stamps: @MainActor () async throws -> [[String: Any]]
    var connect: @MainActor (_ batchId: String, _ relay: String?) async -> SwarmStorage.ConnectAnswer
    /// `eth_call` to the PostageStamp contract on Gnosis: the result hex,
    /// and whether the read was verified (Myotis, or a quorum).
    var postageCall: @MainActor (_ data: String) async throws -> (result: String, verified: Bool)
    /// The vault's node-wallet key; `nil` while the vault is locked.
    var ownerKey: @MainActor () -> (address: String, privateKey: Data)?
    var now: @MainActor () -> Date = { .now }

    static func live(bee: BeeAPIClient, chain: ChainDataRouter, vault: Vault) -> SwarmStorageService {
        SwarmStorageService(
            nodeAddress: {
                let dict = try await bee.getJSON("/addresses")
                guard let address = dict["ethereum"] as? String else { throw BeeAPIClient.Error.malformedResponse }
                return address
            },
            health: { try await bee.getJSON("/health") },
            stamps: {
                let dict = try await bee.getJSON("/stamps")
                return (dict["stamps"] as? [[String: Any]]) ?? []
            },
            connect: { batchId, relay in await bee.connectStorageBatch(batchId: batchId, relay: relay) },
            postageCall: { data in
                let answer = try await chain.request(
                    chainID: SwarmStorage.gnosisChainID,
                    method: "eth_call",
                    params: [["to": SwarmStorage.postageStamp, "data": data], "latest"]
                )
                guard let result = answer.result as? String else { throw BeeAPIClient.Error.malformedResponse }
                return (result, answer.trust.level == .verified)
            },
            ownerKey: {
                guard vault.state == .unlocked, let key = try? vault.signingKey(at: .beeWallet),
                      let address = try? key.ethereumAddress else { return nil }
                return (address, key.privateKey)
            }
        )
    }

    // MARK: - Owner

    /// The storage owner: the vault's node wallet, but only while Ant
    /// stamps with that key. A node that started before the identity was
    /// set up, or whose re-keying failed, runs with a key of its own; a
    /// batch bought for the vault's address would be one it can't use.
    func owner() async throws -> String {
        guard let key = ownerKey() else { throw SwarmStorage.Failure.vaultLocked }
        let owner = Hex.checksummed(key.address)
        let node: String
        do {
            node = try await nodeAddress()
        } catch {
            throw Self.nodeFailure(error)
        }
        guard Hex.checksummed(node) == owner else {
            throw SwarmStorage.Failure.notReady(SwarmStorage.nodeKeyMismatchMessage)
        }
        return owner
    }

    static func nodeFailure(_ error: Error) -> SwarmStorage.Failure {
        switch error {
        case BeeAPIClient.Error.notRunning, BeeAPIClient.Error.timedOut:
            return .nodeStopped
        default:
            return .notReady((error as? LocalizedError)?.errorDescription ?? "The node is not ready")
        }
    }

    // MARK: - Adding a batch

    /// What `swarm_addBatch` would do, checked against the chain and the
    /// node: all the add prompt shows. Run again before the batch is
    /// handed over.
    struct AddDescription: Equatable {
        let batchId: String
        let owner: String
        let depth: Int
        let bucketDepth: Int
        let capacityBytes: Int
        let expiresAt: Date?
        let relay: String?
        let verified: Bool
        /// This origin added the batch before (a new relay, a retry): the
        /// only add storage auto-approve may answer.
        let addedBefore: Bool

        var relayHost: String? { SwarmStorage.relayHost(relay) }
    }

    /// SWIP §"swarm_addBatch" checks 1, 2 and 4 (3, the relay, is a
    /// parameter check). Only ever called for an origin that holds the
    /// storage grant: the owner check would otherwise tell any site
    /// whether a batch belongs to the address the grant protects.
    func describeAdd(batchId: String, relay: String?, origin: String, claimant: String?) async throws -> AddDescription {
        let owner = try await owner()
        let read: ChainRead
        do {
            read = try await readBatch(batchId)
        } catch {
            throw SwarmStorage.Failure.notReady("Could not read the batch from Gnosis: \(error.localizedDescription)")
        }
        guard let batch = read.batch else { throw SwarmStorage.Failure.invalid("batch_not_found", "No such batch on chain") }
        guard batch.owner == owner else {
            throw SwarmStorage.Failure.invalid("not_batch_owner", "The batch is owned by another address")
        }
        guard read.funded else { throw SwarmStorage.Failure.invalid("batch_expired", "The batch's balance has run out") }
        let addedBefore = try await checkClaim(batchId: batchId, origin: origin, claimant: claimant)
        return AddDescription(
            batchId: batchId, owner: owner, depth: batch.depth, bucketDepth: batch.bucketDepth,
            capacityBytes: StampMath.effectiveBytes(forDepth: batch.depth), expiresAt: read.expiresAt,
            relay: relay, verified: read.verified, addedBefore: addedBefore
        )
    }

    struct ChainRead: Equatable {
        let batch: SwarmStorage.ChainBatch?
        let funded: Bool
        let expiresAt: Date?
        let verified: Bool
    }

    /// The batch as the PostageStamp contract has it, with its expiry at
    /// today's price. `verified` only when all three reads were.
    func readBatch(_ batchId: String) async throws -> ChainRead {
        let first = try await postageCall(SwarmStorage.batchesCall(batchId))
        guard let decoded = SwarmStorage.decodeBatch(first.result) else { throw BeeAPIClient.Error.malformedResponse }
        guard let batch = decoded else {
            return ChainRead(batch: nil, funded: false, expiresAt: nil, verified: first.verified)
        }
        let remainingCall = try await postageCall(SwarmStorage.remainingBalanceCall(batchId))
        let priceCall = try await postageCall(SwarmStorage.lastPriceCall)
        guard let remaining = SwarmStorage.decodeUInt(remainingCall.result),
              let price = SwarmStorage.decodeUInt(priceCall.result) else {
            throw BeeAPIClient.Error.malformedResponse
        }
        return ChainRead(
            batch: batch, funded: remaining > 0,
            expiresAt: SwarmStorage.expiresAt(remaining: remaining, price: price, now: now()),
            verified: first.verified && remainingCall.verified && priceCall.verified
        )
    }

    /// Whether `origin` may hand `batchId` to the node; `true` when it
    /// added the batch before. Ant's connect re-binds a registered batch
    /// to the relay it is given, so a batch the node already holds can
    /// only be re-added by the origin that added it: never the user's own
    /// batch, or one another site added. Both refusals are the same
    /// `batch_in_use`. Fails closed while the node's batches can't be
    /// read, and while Ant is still finding the batches its wallet owns.
    func checkClaim(batchId: String, origin: String, claimant: String?) async throws -> Bool {
        if let claimant {
            guard claimant == origin else { throw SwarmStorage.Failure.invalid("batch_in_use", SwarmStorage.batchInUseMessage) }
            return true
        }
        let healthDict: [String: Any]
        do {
            healthDict = try await health()
        } catch {
            throw Self.nodeFailure(error)
        }
        guard SwarmStorage.walletScanFinished(healthDict) else {
            throw SwarmStorage.Failure.notReady(SwarmStorage.rediscoveryMessage)
        }
        let held: [[String: Any]]
        do {
            held = try await stamps()
        } catch BeeAPIClient.Error.notRunning {
            throw SwarmStorage.Failure.nodeStopped
        } catch {
            throw SwarmStorage.Failure.notReady("Could not read the node's batches")
        }
        if held.contains(where: { SwarmStorage.normalizeBatchId($0["batchID"]) == batchId }) {
            throw SwarmStorage.Failure.invalid("batch_in_use", SwarmStorage.batchInUseMessage)
        }
        return false
    }

    /// Hands a described batch to the node. `nil` when adopted.
    func connectBatch(batchId: String, relay: String?) async -> SwarmStorage.Failure? {
        SwarmStorage.failure(for: await connect(batchId, relay))
    }

    // MARK: - Status

    /// The batches an origin added, as the node has them now. The owner
    /// is the node's address (the storage owner while it stamps with the
    /// vault's key); `nil` when the node didn't say.
    func status(added: [(batchId: String, relay: String?)]) async throws -> [SwarmStorage.BatchStatus] {
        let held: [[String: Any]]
        do {
            held = try await stamps()
        } catch {
            throw SwarmStorage.Failure.nodeStopped
        }
        let owner = try? await nodeAddress()
        return SwarmStorage.status(added: added, stamps: held, owner: owner.map(Hex.checksummed), now: now())
    }

    // MARK: - Sign-in

    /// `swarm_signIn`'s result for a page at `origin`. The key is read
    /// again after the node answers, and must still be the vault's and
    /// the address the message states.
    func signIn(origin: OriginIdentity, request: SwarmStorage.SignInRequest) async throws -> [String: Any] {
        guard let site = SwarmStorage.signInOrigin(origin) else {
            throw SwarmStorage.Failure.invalid(SwarmRouter.ErrorPayload.Reason.unsupportedOrigin, "Only https pages can sign in")
        }
        let address = try await owner()
        guard let key = ownerKey() else { throw SwarmStorage.Failure.vaultLocked }
        guard Hex.checksummed(key.address) == address else {
            throw SwarmStorage.Failure.notReady(SwarmStorage.nodeKeyMismatchMessage)
        }
        let message = SwarmStorage.signInMessage(
            scheme: site.scheme, domain: site.domain, uri: site.uri, address: address,
            nonce: request.nonce, issuedAt: now(), expirationTime: request.expirationTime
        )
        let signature: String
        do {
            signature = try SwarmStorage.signPersonal(message: message, privateKey: key.privateKey)
        } catch {
            throw SwarmStorage.Failure(code: SwarmRouter.ErrorPayload.Code.internalError, reason: "internal_error",
                                       message: "Couldn't sign: \(error)")
        }
        return ["message": message, "signature": signature, "address": address]
    }
}

/// One `swarm_addBatch` at a time per origin, across tabs: the claim
/// re-check, the limit and Ant's connect run in order, so two adds from
/// one site can't both pass the limit or race their claims.
@MainActor
final class SwarmStorageAddQueue {
    private var tails: [String: Task<Void, Never>] = [:]

    func run<T>(origin: String, _ body: @escaping @MainActor () async -> T) async -> T {
        let previous = tails[origin]
        let task = Task { @MainActor in
            await previous?.value
            return await body()
        }
        tails[origin] = Task { @MainActor in _ = await task.value }
        return await task.value
    }
}
