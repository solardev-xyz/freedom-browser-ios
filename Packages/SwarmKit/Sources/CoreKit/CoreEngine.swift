import Foundation
import FreedomMobile

/// Where the engine keeps its files. Everything that opens an engine on
/// these files must use the same `CoreProfile`: the lock that keeps two
/// engines apart is named after `identity` and lies in `locks`.
public struct CoreProfile: Sendable, Equatable {
    public var identity: URL
    public var locks: URL
    public var freedomRoot: URL
    public var beeRoot: URL?
    public var radicleRoot: URL?
    /// The Swarm node's own folder, outside the profile. The engine takes a
    /// wallet's key off there that the app before it wrote.
    public var swarmFolder: URL
    /// Whether there is anything on the phone of the app before the engine.
    /// Until all of that is taken over, the engine loads none of the stores
    /// it goes to. A single `false` is for good.
    public var hasOldApp: Bool

    public init(
        identity: URL, locks: URL, freedomRoot: URL, beeRoot: URL? = nil, radicleRoot: URL? = nil,
        swarmFolder: URL, hasOldApp: Bool
    ) {
        self.identity = identity
        self.locks = locks
        self.freedomRoot = freedomRoot
        self.beeRoot = beeRoot
        self.radicleRoot = radicleRoot
        self.swarmFolder = swarmFolder
        self.hasOldApp = hasOldApp
    }

    /// A profile below one folder of its own.
    public init(root: URL, swarmFolder: URL, hasOldApp: Bool) {
        self.init(
            identity: root.appending(path: "identity", directoryHint: .isDirectory),
            locks: root.appending(path: "locks", directoryHint: .isDirectory),
            freedomRoot: root.appending(path: "freedom", directoryHint: .isDirectory),
            swarmFolder: swarmFolder,
            hasOldApp: hasOldApp
        )
    }
}

/// Why an engine ended (freedom-core design 0018, How an engine ends).
public enum CoreEnd: Error, Sendable, Equatable {
    /// It was asked to.
    case closed
    /// A bug in the engine. Another one can be opened.
    case failed
    /// The profile's storage can't be used.
    case storage
    /// Something else holds the profile.
    case lockHeld
    /// The app sent a frame the engine can't take, or the engine sent one
    /// the app can't: a bug in one of them.
    case protocolError
    /// It stopped answering. It can't be killed, so no other can be opened
    /// until the app starts again.
    case hung
}

/// Why no engine was started at all.
public enum CoreStartError: Error, Sendable, Equatable {
    /// One runs in this process already.
    case running
    /// It can't be started like this (`FREEDOM_CORE_ERR_*`).
    case refused(Int32)
}

/// The engine as a session sees it. Tests put a scripted one in its place.
protocol CoreLink: Sendable {
    /// What the engine is called in the C functions beside this.
    var number: UInt64 { get }
    /// Sends one frame. Waits while the engine has much unread, so never on
    /// the main thread. A frame for an engine that has ended goes nowhere:
    /// its end is reported anyway.
    func send(kind: UInt8, _ payload: Data)
    /// Asks it to end, and returns at once.
    func close()
}

enum CoreLinkEvent: Sendable {
    case frame(kind: UInt8, payload: Data)
    /// The last one.
    case ended(CoreEnd)
}

/// One run of freedom-core's engine, through its C functions
/// (`freedom_core.h`).
struct CoreEngine: CoreLink {
    let number: UInt64

    /// `events` is called on the engine's threads, frames in order;
    /// `log` with one JSON line at a time.
    static func open(
        _ profile: CoreProfile,
        log: @escaping @Sendable (String) -> Void,
        events: @escaping @Sendable (CoreLinkEvent) -> Void
    ) throws -> CoreEngine {
        let config = try JSONEncoder().encode(Config(profile))
        let receiver = Unmanaged.passRetained(Receiver(log: log, events: events))
        var number: UInt64 = 0
        let status = String(decoding: config, as: UTF8.self).withCString {
            freedom_core_open($0, Receiver.callbacks, receiver.toOpaque(), &number)
        }
        guard status == FREEDOM_CORE_OK else {
            receiver.release() // Nothing will be called.
            throw status == FREEDOM_CORE_ERR_RUNNING ? CoreStartError.running : .refused(status)
        }
        return CoreEngine(number: number)
    }

    func send(kind: UInt8, _ payload: Data) {
        payload.withUnsafeBytes { bytes in
            _ = freedom_core_send(number, kind, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    func close() {
        freedom_core_close(number)
    }

    private struct Config: Encodable {
        let identity_dir: String
        let lock_dir: String
        let freedom_root: String
        let bee_root: String?
        let radicle_root: String?

        init(_ profile: CoreProfile) {
            identity_dir = Self.path(profile.identity)
            lock_dir = Self.path(profile.locks)
            freedom_root = Self.path(profile.freedomRoot)
            bee_root = profile.beeRoot.map(Self.path)
            radicle_root = profile.radicleRoot.map(Self.path)
        }

        static func path(_ url: URL) -> String { url.corePath }
    }

    /// The callbacks' context: retained for the engine, released in its last
    /// call.
    private final class Receiver: Sendable {
        let log: @Sendable (String) -> Void
        let events: @Sendable (CoreLinkEvent) -> Void

        init(log: @escaping @Sendable (String) -> Void, events: @escaping @Sendable (CoreLinkEvent) -> Void) {
            self.log = log
            self.events = events
        }

        static func at(_ context: UnsafeMutableRawPointer?) -> Unmanaged<Receiver>? {
            context.map { Unmanaged.fromOpaque($0) }
        }

        static var callbacks: FreedomCoreCallbacks {
            FreedomCoreCallbacks(
                frame: { context, kind, payload, length in
                    let copy = payload.map { Data(bytes: $0, count: length) } ?? Data()
                    Receiver.at(context)?.takeUnretainedValue().events(.frame(kind: kind, payload: copy))
                },
                log: { context, line in
                    guard let line else { return }
                    Receiver.at(context)?.takeUnretainedValue().log(String(cString: line))
                },
                ended: { context, end in
                    Receiver.at(context)?.takeRetainedValue().events(.ended(CoreEnd(code: end)))
                }
            )
        }
    }
}

extension URL {
    /// The path as the engine takes it: absolute, without a trailing slash.
    var corePath: String { standardizedFileURL.path(percentEncoded: false).trimmingTrailingSlash }
}

private extension String {
    var trimmingTrailingSlash: String { count > 1 && hasSuffix("/") ? String(dropLast()) : self }
}

private extension CoreEnd {
    init(code: Int32) {
        self = switch code {
        case FREEDOM_CORE_END_CLOSED: .closed
        case FREEDOM_CORE_END_STORAGE: .storage
        case FREEDOM_CORE_END_LOCK_HELD: .lockHeld
        case FREEDOM_CORE_END_PROTOCOL: .protocolError
        default: .failed
        }
    }
}

/// What a page's permissions are kept under.
public enum CorePageKey {
    /// Of the page the app shows at `address`; nil for one that can't be
    /// told from others. It needs no engine that runs.
    public static func key(of address: String) -> String? {
        guard let key = address.withCString({ freedom_core_page_key($0) }) else { return nil }
        defer { freedom_core_free_string(key) }
        return String(cString: key)
    }
}
