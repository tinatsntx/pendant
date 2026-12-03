import Foundation

/// A stream whose producer waits while its reader is behind (backpressure).
///
/// `AsyncThrowingStream`'s own continuation queues without bound: a producer that decodes faster
/// than the screen reads would hold every decoded event in memory. Here the producer's `send` returns
/// only while the events waiting for the reader add up to at most `limit` bytes (by `size`), so at
/// most `limit` bytes plus the one event just sent are ever queued. A network adapter that waits stops
/// reading its response body, whose own buffer then fills and fails the request, stopping it.
///
/// The producer runs in its own task. When the reader cancels or drops the stream, the task is
/// cancelled and a waiting `send` throws `CancellationError`.
public final class EventPipe<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let size: @Sendable (Element) -> Int
    private var queue: [Element] = []
    private var queuedBytes = 0
    private var finished = false
    private var failure: Error?
    private var cancelled = false
    private var reader: CheckedContinuation<Element?, Error>?
    private var producer: CheckedContinuation<Void, Error>?
    private var onCancel: (@Sendable () -> Void)?

    init(limit: Int, size: @escaping @Sendable (Element) -> Int) {
        self.limit = max(0, limit)
        self.size = size
    }

    /// Runs `produce` in a task, feeding a stream. The stream ends when `produce` returns, and throws
    /// what it throws (`CancellationError` once the reader has gone).
    public static func stream(limit: Int, size: @escaping @Sendable (Element) -> Int,
                              produce: @escaping @Sendable (EventPipe<Element>) async throws -> Void) -> AsyncThrowingStream<Element, Error> {
        let pipe = EventPipe(limit: limit, size: size)
        let task = Task {
            do {
                try await produce(pipe)
                pipe.finish()
            } catch {
                pipe.finish(throwing: Task.isCancelled ? CancellationError() : error)
            }
        }
        pipe.setOnCancel { task.cancel() }
        // Held only by the stream: when the reader drops the stream, the producer is cancelled.
        let reader = Reader(pipe: pipe)
        return AsyncThrowingStream(unfolding: { try await reader.pipe.next() })
    }

    private final class Reader: Sendable {
        let pipe: EventPipe<Element>
        init(pipe: EventPipe<Element>) { self.pipe = pipe }
        deinit { pipe.cancel() }
    }

    private enum SendStep { case handOff(CheckedContinuation<Element?, Error>), queued, wait, gone }
    private enum NextStep { case value(Element, CheckedContinuation<Void, Error>?), end(Error?), wait, gone }

    /// The bytes sent but not yet read, for tests.
    var pendingBytes: Int { locked { queuedBytes } }

    /// Hands `element` to the reader, waiting while the reader is more than `limit` bytes behind.
    /// Throws `CancellationError` once the reader has gone.
    public func send(_ element: Element) async throws {
        let step: SendStep = locked {
            if cancelled || finished { return .gone }
            if let waiting = reader {
                reader = nil
                return .handOff(waiting)
            }
            queue.append(element)
            queuedBytes += size(element)
            return queuedBytes > limit ? .wait : .queued
        }
        switch step {
        case .gone: throw CancellationError()
        case .handOff(let waiting): waiting.resume(returning: element)
        case .queued: break
        case .wait:
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let resume: Result<Void, Error>? = locked {
                        if cancelled { return .failure(CancellationError()) }
                        if queuedBytes <= limit { return .success(()) }
                        producer = continuation
                        return nil
                    }
                    if let resume { continuation.resume(with: resume) }
                }
            } onCancel: {
                self.cancel()
            }
        }
    }

    func finish(throwing error: Error? = nil) {
        let waiting: CheckedContinuation<Element?, Error>? = locked {
            guard !finished, !cancelled else { return nil }
            finished = true
            failure = error
            defer { reader = nil }
            return reader
        }
        guard let waiting else { return }
        if let error {
            locked { failure = nil }
            waiting.resume(throwing: error)
        } else {
            waiting.resume(returning: nil)
        }
    }

    func next() async throws -> Element? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Element?, Error>) in
                let step: NextStep = locked {
                    if cancelled { return .gone }
                    if !queue.isEmpty {
                        let element = queue.removeFirst()
                        queuedBytes -= size(element)
                        var wake: CheckedContinuation<Void, Error>?
                        if queuedBytes <= limit, let waiting = producer {
                            producer = nil
                            wake = waiting
                        }
                        return .value(element, wake)
                    }
                    if finished {
                        defer { failure = nil }
                        return .end(failure)
                    }
                    reader = continuation
                    return .wait
                }
                switch step {
                case .gone: continuation.resume(throwing: CancellationError())
                case .value(let element, let wake):
                    wake?.resume()
                    continuation.resume(returning: element)
                case .end(let error?): continuation.resume(throwing: error)
                case .end(nil): continuation.resume(returning: nil)
                case .wait: break
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    /// The reader has gone: drop what is queued, wake both sides and cancel the producer.
    func cancel() {
        let (waitingReader, waitingProducer, handler) = locked {
            () -> (CheckedContinuation<Element?, Error>?, CheckedContinuation<Void, Error>?, (@Sendable () -> Void)?) in
            guard !cancelled else { return (nil, nil, nil) }
            cancelled = true
            queue.removeAll()
            queuedBytes = 0
            defer { reader = nil; producer = nil; onCancel = nil }
            return (reader, producer, onCancel)
        }
        waitingReader?.resume(throwing: CancellationError())
        waitingProducer?.resume(throwing: CancellationError())
        handler?()
    }

    private func setOnCancel(_ handler: @escaping @Sendable () -> Void) {
        let already: Bool = locked {
            if cancelled { return true }
            onCancel = handler
            return false
        }
        if already { handler() }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

extension ModelEvent {
    /// The bytes this event holds, for `EventPipe`.
    public var retainedBytes: Int {
        switch self {
        case .text(let text): 16 + text.utf8.count
        case .toolCall(let id, let name, let arguments): 16 + WireLimits.size(id, name, arguments)
        case .usage, .finished: 16
        }
    }
}

extension RoutedEvent {
    var retainedBytes: Int {
        if case .event(let event) = self { event.retainedBytes } else { 64 }
    }
}

/// How far ahead of its reader a model stream may run, in bytes of decoded events.
public enum StreamLimits {
    public static let maximumQueuedEventBytes = 64 << 10
}
