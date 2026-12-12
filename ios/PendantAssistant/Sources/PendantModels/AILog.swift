import Foundation
#if canImport(os)
import os
#endif

/// The one logging helper for the model layer and its transport (§4.5).
///
/// It takes a static message, numbers and enums only, so no transcript text, prompt, answer, key,
/// provider error body or host can reach `os_log`. A source test checks that nothing else in these
/// targets logs.
public enum AILog {
    public enum Category: String, Sendable { case transport, ledger, keys, gate, cards, todos, recaps }

    /// One value to log. Each case carries a number or a closed enum, never free text.
    public enum Value: Sendable, Equatable, CustomStringConvertible {
        case status(Int)
        case count(Int)
        case milliseconds(Int)
        case error(ErrorKind)
        case refusal(OutboundRefusal)
        case locality(Locality)

        public var description: String {
            switch self {
            case .status(let code): "status=\(code)"
            case .count(let count): "count=\(count)"
            case .milliseconds(let value): "ms=\(value)"
            case .error(let kind): "error=\(kind.rawValue)"
            case .refusal(let reason): "refusal=\(reason.rawValue)"
            case .locality(let locality): "locality=\(locality)"
            }
        }
    }

    /// A text-free error type for logs and the activity log.
    public enum ErrorKind: String, Sendable, Codable, Equatable {
        case notConfigured, unauthorized, rateLimited, overBudget, offline, contextTooLong, server
        case invalidResponse, responseTooLarge, unavailable, blocked, cancelled, other

        public init(_ error: Error) {
            if error is CancellationError { self = .cancelled; return }
            guard let error = error as? ModelError else { self = .other; return }
            switch error {
            case .notConfigured: self = .notConfigured
            case .unauthorized: self = .unauthorized
            case .rateLimited: self = .rateLimited
            case .overBudget: self = .overBudget
            case .offline: self = .offline
            case .contextTooLong: self = .contextTooLong
            case .server: self = .server
            case .invalidResponse: self = .invalidResponse
            case .responseTooLarge: self = .responseTooLarge
            // Logged as the model being unavailable, as before it had a case of its own.
            case .unavailable, .unsupportedLanguage: self = .unavailable
            case .blocked: self = .blocked
            }
        }
    }

    /// Tests read what would have been logged here. The rendered line is the static message and the
    /// values' descriptions, which is exactly what reaches `os_log`.
    nonisolated(unsafe) private static var sink: (@Sendable (String) -> Void)?
    private static let sinkLock = NSLock()

    public static func setTestSink(_ sink: (@Sendable (String) -> Void)?) {
        sinkLock.lock()
        defer { sinkLock.unlock() }
        Self.sink = sink
    }

    public static func notice(_ category: Category, _ message: StaticString, _ values: Value...) {
        let line = render(category, message, values)
        sinkLock.lock()
        let sink = Self.sink
        sinkLock.unlock()
        sink?(line)
        #if canImport(os)
        Logger(subsystem: "com.tinatsntx.pendantkeeper.ai", category: category.rawValue).notice("\(line, privacy: .public)")
        #endif
    }

    static func render(_ category: Category, _ message: StaticString, _ values: [Value]) -> String {
        ([category.rawValue + ":", message.description] + values.map(\.description)).joined(separator: " ")
    }
}
