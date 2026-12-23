import Foundation
import FreedomMobile
import Synchronization

/// Asks a server whose address a contract gave (CCIP-Read, EIP-3668):
/// https, a public name, no redirect. Every address the name leads to is
/// checked as it is connected to, which `URLSession` can't do: a contract
/// must not reach into the user's own network.
public enum CoreGateway {
    /// GET, or POST with a JSON body. The body of an answer is there for a
    /// 2xx only. Takes as long as it takes; cancelling the task ends it.
    public static func fetch(_ url: String, post body: Data?, upTo limit: Int) async throws -> (status: Int, body: Data) {
        guard !url.contains("\0") else { throw CoreRefusal.refused }
        let request = Request()
        let answer = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Answer, Error>) in
                let context = Unmanaged.passRetained(Reply(reply))
                let number = url.withCString { url in
                    (body ?? Data()).withUnsafeBytes { bytes in
                        // An empty body is one; none is a GET.
                        let empty = UnsafePointer<UInt8>(bitPattern: 1)
                        let start = bytes.bindMemory(to: UInt8.self).baseAddress ?? empty
                        return freedom_gateway_fetch(
                            url, body == nil ? nil : start, bytes.count, limit, context.toOpaque()
                        ) { context, status, body, length in
                            guard let context else { return }
                            let copy = body.map { Data(bytes: $0, count: length) } ?? Data()
                            Unmanaged<Reply>.fromOpaque(context).takeRetainedValue()
                                .reply.resume(returning: Answer(status: status, body: copy))
                        }
                    }
                }
                if number == 0 {
                    context.release() // Nothing will be called.
                    reply.resume(throwing: CoreRefusal.refused)
                } else {
                    request.started(number)
                }
            }
        } onCancel: {
            request.cancel()
        }
        switch answer.status {
        case FREEDOM_GATEWAY_REFUSED: throw CoreRefusal.refused
        case FREEDOM_GATEWAY_TOO_LARGE: throw CoreRefusal.tooLarge
        case FREEDOM_GATEWAY_CANCELLED: throw CancellationError()
        case ..<0: throw CoreRefusal.network
        default: return (Int(answer.status), answer.body)
        }
    }

    private struct Answer: Sendable {
        let status: Int32
        let body: Data
    }

    private final class Reply: Sendable {
        let reply: CheckedContinuation<Answer, Error>
        init(_ reply: CheckedContinuation<Answer, Error>) { self.reply = reply }
    }

    /// A request's number is known only once it runs, and its task may be
    /// cancelled before that.
    private final class Request: Sendable {
        private enum State { case new, running(UInt64), cancelled }
        private let state = Mutex(State.new)

        func started(_ number: UInt64) {
            let isCancelled = state.withLock { state in
                if case .cancelled = state { return true }
                state = .running(number)
                return false
            }
            if isCancelled { freedom_gateway_cancel(number) }
        }

        func cancel() {
            let number: UInt64? = state.withLock { state in
                defer { state = .cancelled }
                if case .running(let number) = state { return number }
                return nil
            }
            if let number { freedom_gateway_cancel(number) }
        }
    }
}
