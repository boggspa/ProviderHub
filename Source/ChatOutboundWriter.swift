import Darwin
import Dispatch
import Foundation

/// One worker attachment, one ordered stream. The UI submits immutable JSON
/// values; only the detached consumer serializes them or waits for pipe space.
@MainActor final class ChatOutboundWriter {
    // ChatModel constructs commands from value types. The dictionary and its
    // nested JSON values are not mutated after submission.
    private struct Frame: @unchecked Sendable { let fields: [String: Any] }
    private let frames: AsyncStream<Frame>.Continuation
    private let channel: DispatchIO
    private let consumer: Task<Void, Never>
    private(set) var accepting = true

    init(handle: FileHandle, failure: @escaping @Sendable () -> Void) throws {
        let fd = handle.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let callbacks = DispatchQueue(label: "ProviderHub.chat.outbound.io", qos: .userInitiated)
        // DispatchIO temporarily owns the descriptor. Close its FileHandle
        // only in the cleanup handler, after the channel relinquishes it.
        let io = DispatchIO(type: .stream, fileDescriptor: fd, queue: callbacks) { _ in try? handle.close() }
        let (stream, continuation) = AsyncStream<Frame>.makeStream()
        frames = continuation
        channel = io
        consumer = Task.detached(priority: .userInitiated) {
            defer { continuation.finish(); io.close() }
            do {
                for await frame in stream {
                    try Task.checkCancellation()
                    var line = try JSONSerialization.data(withJSONObject: frame.fields)
                    line.append(10)
                    try Task.checkCancellation()
                    let bytes = line.withUnsafeBytes { DispatchData(bytes: $0) }
                    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                        io.write(offset: 0, data: bytes, queue: callbacks) { finished, _, error in
                            guard finished else { return }
                            if error == 0 { done.resume() }
                            else { done.resume(throwing: POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)) }
                        }
                    }
                }
            } catch {
                continuation.finish()
                if !Task.isCancelled { failure() }
            }
        }
    }

    /// A successful submission is not a worker acknowledgement.
    func submit(_ fields: [String: Any]) -> Bool {
        guard accepting else { return false }
        if case .enqueued = frames.yield(Frame(fields: fields)) { return true }
        return false
    }

    /// Graceful shutdown: drain earlier frames, including the shutdown command.
    func finish() {
        accepting = false
        frames.finish()
    }

    /// Replacing an attachment abandons its queue. In-flight bytes and queued
    /// commands can never be redirected into the replacement worker's pipe.
    func cancel() {
        accepting = false
        consumer.cancel()
        frames.finish()
        channel.close(flags: .stop)
    }

    deinit {
        frames.finish()
        if accepting { consumer.cancel(); channel.close(flags: .stop) }
    }
}
