import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

/// One scripted reply from the stub.
struct StubReply: Sendable {
    var status: Int = 200
    var headers: [String: String] = ["content-type": "text/event-stream"]
    var chunks: [Data] = []
    /// Keep the connection open after the chunks until the client cancels.
    var hang = false
    /// Redirect to this URL instead of answering.
    var redirect: URL?
    /// Fail with this error instead of answering.
    var failure: URLError.Code?

    static func sse(_ body: String, chunkSize: Int? = nil) -> StubReply {
        StubReply(chunks: split(Data(body.utf8), chunkSize))
    }

    static func json(_ status: Int, _ body: String, headers: [String: String] = [:]) -> StubReply {
        StubReply(status: status, headers: ["content-type": "application/json"].merging(headers) { $1 }, chunks: [Data(body.utf8)])
    }

    static func split(_ data: Data, _ size: Int?) -> [Data] {
        guard let size, size > 0 else { return [data] }
        return stride(from: 0, to: data.count, by: size).map { data.subdata(in: $0..<min($0 + size, data.count)) }
    }
}

/// What one request looked like when it reached the stub.
struct StubRequest: Sendable {
    var url: URL
    var method: String
    var headers: [String: String]
    var body: Data

    func header(_ name: String) -> String? { headers.first { $0.key.lowercased() == name.lowercased() }?.value }
    var json: JSONValue? { try? JSONDecoder().decode(JSONValue.self, from: body) }
}

/// A scripted server for one host. Each test uses its own host name, so tests can run in parallel.
final class StubServer: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [StubReply]
    private var _requests: [StubRequest] = []
    private var _stops = 0
    let host: String

    init(host: String, replies: [StubReply]) {
        self.host = host
        self.replies = replies
        StubURLProtocol.register(self)
    }

    deinit { StubURLProtocol.unregister(host, ifStill: ObjectIdentifier(self)) }

    var requests: [StubRequest] { locked { _requests } }
    /// Loads the client stopped before they finished, such as on cancel.
    var stops: Int { locked { _stops } }

    func next(for request: StubRequest) -> StubReply {
        locked {
            _requests.append(request)
            return replies.isEmpty ? StubReply(status: 500) : replies.removeFirst()
        }
    }

    func recordStop() { locked { _stops += 1 } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// A URL protocol that answers from `StubServer`s and never touches the network. A request for a
/// host with no server fails, and is recorded so tests can assert that nothing reached it.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var _strayHosts: [String] = []
    private static let lock = NSLock()

    /// The table holds servers weakly: a server's own deinit removes it, and no server is ever
    /// released while the lock is held (its deinit takes the lock again).
    nonisolated(unsafe) private static var registered: [String: WeakServer] = [:]
    private struct WeakServer { weak var server: StubServer? }

    static func register(_ server: StubServer) { lock.lock(); registered[server.host] = WeakServer(server: server); lock.unlock() }
    /// Removes the host only while it still names this server, so a later server for the same host stays.
    static func unregister(_ host: String, ifStill id: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        if let current = registered[host], current.server.map(ObjectIdentifier.init) ?? id == id { registered[host] = nil }
    }
    static func server(_ host: String) -> StubServer? {
        lock.lock()
        let server = registered[host]?.server
        lock.unlock()
        return server
    }
    static func recordStray(_ host: String) { lock.lock(); _strayHosts.append(host); lock.unlock() }
    static func strayRequests(to host: String) -> Int { lock.lock(); defer { lock.unlock() }; return _strayHosts.filter { $0 == host }.count }

    private let stateLock = NSLock()
    private var stopped = false
    private var finished = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else { return }
        guard let server = Self.server(host) else {
            Self.recordStray(host)
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let reply = server.next(for: StubRequest(url: url, method: request.httpMethod ?? "GET",
                                                 headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request)))
        if let code = reply.failure {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        if let target = reply.redirect {
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let queue = DispatchQueue(label: "stub")
        var delay = 0.0
        for chunk in reply.chunks {
            delay += 0.002
            queue.asyncAfter(deadline: .now() + delay) { [self] in
                guard !isStopped else { return }
                client?.urlProtocol(self, didLoad: chunk)
            }
        }
        guard !reply.hang else { return }
        queue.asyncAfter(deadline: .now() + delay + 0.002) { [self] in
            guard !isStopped else { return }
            stateLock.lock(); finished = true; stateLock.unlock()
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stateLock.lock()
        let wasActive = !stopped && !finished
        stopped = true
        stateLock.unlock()
        if wasActive, let host = request.url?.host?.lowercased() { Self.server(host)?.recordStop() }
    }

    private var isStopped: Bool { stateLock.lock(); defer { stateLock.unlock() }; return stopped }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// A test rig: a unique host, a stub server, keys, ledger, activity log and gate.
struct Rig {
    let server: StubServer
    let credentials = InMemoryCredentialStore()
    let storage = InMemoryUsageStorage()
    let ledger: UsageLedger
    let activity: ActivityLog
    let sleeps = Recorder<TimeInterval>()
    var policies: [Feature: FeaturePolicy]
    var marks: any PrivacyMarks
    var budget: Double?

    init(host: String, replies: [StubReply], policies: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)],
         marks: any PrivacyMarks = FixedPrivacyMarks(privateIDs: []), budget: Double? = 10) {
        server = StubServer(host: host, replies: replies)
        ledger = UsageLedger(storage: storage)
        activity = ActivityLog(storage: storage)
        self.policies = policies
        self.marks = marks
        self.budget = budget
    }

    var environment: TransportEnvironment {
        let policies = policies, budget = budget, sleeps = sleeps
        return TransportEnvironment(
            credentials: credentials, ledger: ledger, activity: activity,
            gate: OutboundGate(policies: { policies }, marks: marks),
            session: SessionOptions(idleTimeout: 10, totalTimeout: 30, protocolClasses: { [StubURLProtocol.self] }),
            budget: { _ in (budget, false) },
            sleep: { sleeps.append($0) })
    }

    func provider(_ spec: ProviderSpec) -> NetworkModelProvider {
        NetworkModelProvider(spec: spec, wire: spec.kind == ProviderKind.anthropicMessages ? .anthropicMessages : .openAIChatCompletions,
                             environment: environment)
    }
}

final class Recorder<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [T] = []
    func append(_ value: T) { lock.lock(); _values.append(value); lock.unlock() }
    var values: [T] { lock.lock(); defer { lock.unlock() }; return _values }
}

/// The origin of `https://host` (or another scheme and port), for saving a test key.
func origin(_ host: String, scheme: String = "https", port: Int? = nil) throws -> KeyOrigin {
    try #require(KeyOrigin("\(scheme)://\(host)\(port.map { ":\($0)" } ?? "")"))
}

/// A unique host per test.
func uniqueHost(_ suffix: String = "example.invalid") -> String {
    "t\(UUID().uuidString.prefix(8).lowercased()).\(suffix)"
}

func anthropicSpec(host: String, price: String = #""price": { "in": 2, "out": 10 }"#, model: String = "claude-sonnet-5-5") throws -> ProviderSpec {
    let config = """
        { "schema": 1, "monthlyBudgetUSD": 10, "providers": [
          { "id": "anthropic", "kind": "anthropic-messages", "name": "Claude", "baseURL": "https://\(host)",
            "auth": "x-api-key", "headers": { "anthropic-version": "2023-06-01" },
            "models": [{ "id": "\(model)", "context": 1000000, "maxOutput": 8192, "json": "schema", \(price) }] } ] }
        """
    return try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider("anthropic"))
}

func openAISpec(id: String = "openai", baseURL: String, auth: String = "bearer", providerPrice: String? = nil,
                modelPrice: String? = #""price": { "in": 2, "out": 10 }"#) throws -> ProviderSpec {
    let modelPriceText = modelPrice.map { ", " + $0 } ?? ""
    let providerPriceText = providerPrice.map { "\"price\": \($0), " } ?? ""
    let config = """
        { "schema": 1, "providers": [
          { "id": "\(id)", "kind": "openai-chat-completions", "name": "Compatible", "baseURL": "\(baseURL)",
            "auth": "\(auth)", "maxTokensField": "max_completion_tokens", \(providerPriceText)"discoverModels": true,
            "models": [{ "id": "chat-model", "context": 100000 \(modelPriceText) }] } ] }
        """
    return try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider(id))
}

func fixture(_ name: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

/// Polls until `condition` holds or about two seconds pass.
func eventually(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<200 {
        if await condition() { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

func drain(_ stream: AsyncThrowingStream<ModelEvent, Error>) async -> (events: [ModelEvent], error: Error?) {
    var events: [ModelEvent] = []
    do {
        for try await event in stream { events.append(event) }
        return (events, nil)
    } catch {
        return (events, error)
    }
}

let markerPrompt = "SYNTHETIC-PROMPT-7f3a the purple kite flew over the synthetic harbour"
let markerSystem = "SYNTHETIC-SYSTEM-1c9e answer from the synthetic notes"
let syntheticKey = "sk-synthetic-TEST-0000-not-a-real-key"

func askRequest(model: String = "claude-sonnet-5-5", sources: TextSources = .ownerTextOnly, background: Bool = false,
                maxOutput: Int = 1000) -> ModelRequest {
    ModelRequest(model: model, system: markerSystem, messages: [.user(markerPrompt)], maxOutputTokens: maxOutput, feature: .ask,
                 background: background, sources: sources, passageCount: 3)
}
