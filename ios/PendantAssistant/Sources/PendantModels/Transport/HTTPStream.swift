#if !KEEPER_AI_NETWORK_DISABLED
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PendantModels

/// Session settings for every request Keeper sends (§4.1): an ephemeral session with no cookies,
/// cache or credential storage, a fresh session per request, and redirects refused.
public struct SessionOptions: Sendable {
    /// Seconds without a byte before a request fails.
    public var idleTimeout: TimeInterval
    /// The longest a whole request may take, including a long streamed answer.
    public var totalTimeout: TimeInterval
    /// Tests install a URL protocol stub here. The app leaves it nil.
    public var protocolClasses: (@Sendable () -> [AnyClass])?
    /// The most body bytes held that the reader has not taken yet. A response that gets further ahead
    /// of its reader fails with `ModelError.responseTooLarge` and is stopped, rather than filling
    /// memory. The adapter reads the body only as fast as decoded events are taken (`EventPipe`).
    public var maximumBufferedBytes: Int

    public init(idleTimeout: TimeInterval = 60, totalTimeout: TimeInterval = 600,
                protocolClasses: (@Sendable () -> [AnyClass])? = nil, maximumBufferedBytes: Int = 16 << 20) {
        self.idleTimeout = idleTimeout
        self.totalTimeout = totalTimeout
        self.protocolClasses = protocolClasses
        self.maximumBufferedBytes = maximumBufferedBytes
    }

    func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = idleTimeout
        configuration.timeoutIntervalForResource = totalTimeout
        #if canImport(Darwin)
        configuration.waitsForConnectivity = false
        #endif
        if let protocolClasses { configuration.protocolClasses = protocolClasses() }
        return configuration
    }
}

/// Counts body bytes that arrived but that the reader has not taken yet.
final class BodyBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = 0
    let limit: Int

    init(limit: Int) { self.limit = limit }

    /// Counts bytes that arrived. False when the reader is now more than `limit` bytes behind.
    func arrived(_ count: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pending += count
        return pending <= limit
    }

    func taken(_ count: Int) {
        lock.lock()
        pending -= count
        lock.unlock()
    }

    var pendingBytes: Int { lock.lock(); defer { lock.unlock() }; return pending }
}

/// A response body: chunks as they arrive, counted out of the buffer as the reader takes them.
struct HTTPBody: AsyncSequence, Sendable {
    typealias Element = Data
    let stream: AsyncThrowingStream<Data, Error>
    let buffer: BodyBuffer

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: AsyncThrowingStream<Data, Error>.AsyncIterator
        let buffer: BodyBuffer

        mutating func next() async throws -> Data? {
            let chunk = try await base.next()
            if let chunk { buffer.taken(chunk.count) }
            return chunk
        }
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: stream.makeAsyncIterator(), buffer: buffer) }
}

/// An open response: its status and headers, and its body as it arrives.
struct HTTPStreamResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: HTTPBody
    let cancel: @Sendable () -> Void

    func header(_ name: String) -> String? {
        headers.first { $0.key.lowercased() == name.lowercased() }?.value
    }

    /// Reads at most `limit` bytes of the body, for error statuses. The body is never logged.
    func collect(limit: Int = 64 << 10) async -> Data {
        var data = Data()
        do {
            for try await chunk in body {
                data.append(chunk.prefix(max(0, limit - data.count)))
                if data.count >= limit { cancel(); break }
            }
        } catch {}
        return data
    }
}

/// Sends one request on its own ephemeral session and streams the body back. This file and the
/// rest of `Transport` are the only code in Keeper that touches the network (§4.1).
enum HTTPStream {
    static func open(_ request: URLRequest, options: SessionOptions) async throws -> HTTPStreamResponse {
        let loader = StreamLoader(originalURL: request.url, bufferLimit: options.maximumBufferedBytes)
        let session = URLSession(configuration: options.configuration(), delegate: loader, delegateQueue: nil)
        let task = session.dataTask(with: request)
        loader.attach(task: task, session: session)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HTTPStreamResponse, Error>) in
                loader.start(continuation)
                task.resume()
            }
        } onCancel: {
            loader.cancel()
        }
    }

    static func map(_ error: Error) -> Error {
        if error is CancellationError || error is ModelError { return error }
        guard let urlError = error as? URLError else { return ModelError.invalidResponse }
        switch urlError.code {
        case .cancelled: return CancellationError()
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .timedOut,
             .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .callIsActive, .secureConnectionFailed:
            return ModelError.offline
        case .appTransportSecurityRequiresSecureConnection: return ModelError.blocked(.insecureScheme)
        default: return ModelError.invalidResponse
        }
    }
}

/// The session delegate for one request. It delivers the response once the first bytes or the end
/// arrive, streams the body, refuses redirects, and checks that the request never left its host.
final class StreamLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let originalURL: URL?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var responseContinuation: CheckedContinuation<HTTPStreamResponse, Error>?
    private var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var body: AsyncThrowingStream<Data, Error>?
    private var cancelled = false
    private let buffer: BodyBuffer

    init(originalURL: URL?, bufferLimit: Int) {
        self.originalURL = originalURL
        self.buffer = BodyBuffer(limit: bufferLimit)
        super.init()
        var continuation: AsyncThrowingStream<Data, Error>.Continuation?
        body = AsyncThrowingStream { continuation = $0 }
        bodyContinuation = continuation
        bodyContinuation?.onTermination = { [weak self] termination in
            if case .cancelled = termination { self?.cancel() }
        }
    }

    func attach(task: URLSessionDataTask, session: URLSession) {
        locked {
            self.task = task
            self.session = session
        }
    }

    func start(_ continuation: CheckedContinuation<HTTPStreamResponse, Error>) {
        let alreadyCancelled = locked { () -> Bool in
            if cancelled { return true }
            responseContinuation = continuation
            return false
        }
        if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
    }

    func cancel() {
        let (task, session, response) = locked { () -> (URLSessionDataTask?, URLSession?, CheckedContinuation<HTTPStreamResponse, Error>?) in
            cancelled = true
            defer { responseContinuation = nil }
            return (self.task, self.session, responseContinuation)
        }
        task?.cancel()
        session?.invalidateAndCancel()
        response?.resume(throwing: CancellationError())
        bodyContinuation?.finish(throwing: CancellationError())
    }

    /// Delivers the response the first time bytes or the end arrive.
    private func deliverResponse(from task: URLSessionTask) -> Bool {
        guard let continuation = locked({ () -> CheckedContinuation<HTTPStreamResponse, Error>? in
            defer { responseContinuation = nil }
            return responseContinuation
        }) else { return true }
        // A request that ended anywhere but its own endpoint is refused, whatever it returned.
        guard let response = task.response as? HTTPURLResponse, Self.sameOrigin(task.currentRequest?.url, originalURL),
              Self.sameOrigin(response.url, originalURL) else {
            continuation.resume(throwing: ModelError.blocked(.hostNotInConfig))
            cancel()
            return false
        }
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        let body = locked { self.body } ?? AsyncThrowingStream { $0.finish() }
        continuation.resume(returning: HTTPStreamResponse(status: response.statusCode, headers: headers,
                                                          body: HTTPBody(stream: body, buffer: buffer),
                                                          cancel: { [weak self] in self?.cancel() }))
        return true
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard deliverResponse(from: dataTask) else { return }
        // A reader this far behind fails the response instead of buffering without bound.
        guard buffer.arrived(data.count) else {
            AILog.notice(.transport, "response buffer full")
            bodyContinuation?.finish(throwing: ModelError.responseTooLarge)
            cancel()
            return
        }
        bodyContinuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        if let error {
            let mapped = HTTPStream.map(error)
            if let continuation = locked({ () -> CheckedContinuation<HTTPStreamResponse, Error>? in
                defer { responseContinuation = nil }
                return responseContinuation
            }) {
                continuation.resume(throwing: mapped)
            }
            bodyContinuation?.finish(throwing: mapped)
            return
        }
        guard deliverResponse(from: task) else { return }
        bodyContinuation?.finish()
    }

    /// Redirects are refused (§4.1): the redirect response itself becomes the final response, which
    /// the adapter reports as an error, so the key never follows a redirect to another host.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func sameOrigin(_ url: URL?, _ original: URL?) -> Bool {
        guard let url, let original else { return url == nil }
        return url.scheme?.lowercased() == original.scheme?.lowercased()
            && HostLocality.host(of: url) == HostLocality.host(of: original)
            && url.port == original.port
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
#endif
