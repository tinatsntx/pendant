#if !KEEPER_AI_NETWORK_DISABLED
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PendantModels

/// What the network adapters share: keys, the usage ledger, the activity log, the outbound gate,
/// session settings, budgets and the clock.
public struct TransportEnvironment: Sendable {
    public var credentials: any CredentialStore
    public var ledger: UsageLedger
    public var activity: ActivityLog
    public var gate: OutboundGate
    public var session: SessionOptions
    /// A provider's monthly budget (nil for no cap) and whether the owner overrode it this month.
    public var budget: @Sendable (String) async -> (limit: Double?, overridden: Bool)
    /// Waits between retries. Tests make it instant.
    public var sleep: @Sendable (TimeInterval) async throws -> Void
    public var now: @Sendable () -> Date
    /// The longest `retry-after` Keeper waits in the foreground. A longer one fails at once with
    /// `rateLimited(retryAfter:)`, so the screen can say when to try again.
    public var maximumRetryDelay: TimeInterval
    /// Whether the app is in the foreground right now. It is read again before every attempt,
    /// retries included: a request that started in the foreground but whose app has since moved to
    /// the background is checked by the gate as a background request, so setup stops and a feature
    /// without background use is refused, and no retry starts in the background.
    public var inForeground: @Sendable () async -> Bool

    public init(credentials: any CredentialStore, ledger: UsageLedger, activity: ActivityLog, gate: OutboundGate,
                session: SessionOptions = SessionOptions(),
                budget: @escaping @Sendable (String) async -> (limit: Double?, overridden: Bool),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(min(max(0, $0), 86_400) * 1_000_000_000)) },
                now: @escaping @Sendable () -> Date = { Date() }, maximumRetryDelay: TimeInterval = 20,
                inForeground: @escaping @Sendable () async -> Bool = { true }) {
        self.credentials = credentials
        self.ledger = ledger
        self.activity = activity
        self.gate = gate
        self.session = session
        self.budget = budget
        self.sleep = sleep
        self.now = now
        self.maximumRetryDelay = maximumRetryDelay
        self.inForeground = inForeground
    }
}

/// The adapters this build has, by `kind` (§3.2), for `ModelRegistry`.
public enum NetworkAdapters {
    public static func factories(_ environment: TransportEnvironment) -> [String: ProviderFactory] {
        [
            ProviderKind.anthropicMessages: { NetworkModelProvider(spec: $0, wire: .anthropicMessages, environment: environment) },
            ProviderKind.openAIChatCompletions: { NetworkModelProvider(spec: $0, wire: .openAIChatCompletions, environment: environment) },
        ]
    }
}

/// A cloud API or a server on the owner's Mac, speaking one of the two wire formats.
public struct NetworkModelProvider: ModelProvider {
    public enum Wire: Sendable { case anthropicMessages, openAIChatCompletions }

    /// Statuses worth another try: rate limits, server errors and Anthropic's "overloaded".
    static let retryableStatuses: Set<Int> = [429, 500, 502, 503, 504, 529]
    /// At most two foreground retries, none in the background (§4.6).
    static let foregroundRetries = 2

    public let spec: ProviderSpec
    public let wire: Wire
    let environment: TransportEnvironment

    public init(spec: ProviderSpec, wire: Wire, environment: TransportEnvironment) {
        self.spec = spec
        self.wire = wire
        self.environment = environment
    }

    public var descriptor: ProviderDescriptor { spec.descriptor }

    /// The models in config. Live lists are fetched only from AI settings, with `ProviderSetup`.
    public func models() async throws -> [ModelDescriptor] {
        spec.models.map { $0.descriptor(provider: spec.id) }
    }

    /// Network adapters report `offline` from `send` rather than probing.
    public func availability() async -> ProviderAvailability { .available }

    public func send(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        send(request, setup: false)
    }

    /// `setup` is the fixed test prompt from AI settings (`ProviderSetup.testPrompt`): it passes the
    /// gate as setup, not as a feature, and is logged as setup. Budget and retries are the same.
    ///
    /// Memory for one response is bounded end to end. Decoded events wait for the reader in an
    /// `EventPipe` of at most `StreamLimits.maximumQueuedEventBytes`; while it is full the parser stops
    /// reading the body, whose unread bytes count against `SessionOptions.maximumBufferedBytes`, and
    /// past that the response fails with `responseTooLarge` and is stopped. The parser holds at most
    /// one line and one event (`ServerSentEventParser`), and the decoder at most
    /// `WireLimits.maximumToolCallBytes` of tool calls still arriving.
    func send(_ request: ModelRequest, setup: Bool) -> AsyncThrowingStream<ModelEvent, Error> {
        EventPipe<ModelEvent>.stream(limit: StreamLimits.maximumQueuedEventBytes, size: { $0.retainedBytes }) { pipe in
            try await run(request, setup: setup, into: pipe)
        }
    }

    private func run(_ request: ModelRequest, setup: Bool, into pipe: EventPipe<ModelEvent>) async throws {
        let purpose: OutboundGate.Purpose = setup
            ? .setup(background: request.background)
            : .feature(request.feature, background: request.background, sources: request.sources)
        let transport = ProviderTransport(spec: spec, environment: environment)
        var log = transport.entry(model: request.model, feature: setup ? "setup" : request.feature.rawValue,
                                  purpose: setup ? .setup : .feature, background: request.background,
                                  passageCount: request.passageCount)
        // The gate first, so a refused request reserves nothing.
        if let refusal = await transport.refusal(for: request.model, purpose: purpose) {
            await transport.record(log, outcome: .blocked(refusal))
            throw ModelError.blocked(refusal)
        }

        // The body is built before the reservation, which is for exactly the output cap it sends.
        let wireRequest: WireRequest
        let headers = spec.headers
        var decoder: any ModelStreamDecoder
        switch wire {
        case .anthropicMessages:
            wireRequest = AnthropicMessagesWire.messagesRequest(request, headers: headers)
            decoder = AnthropicStreamDecoder()
        case .openAIChatCompletions:
            wireRequest = OpenAIChatWire.chatRequest(request, headers: headers, maxTokensField: spec.maxTokensField)
            decoder = OpenAIStreamDecoder()
        }
        guard let outputCap = wireRequest.outputCap else {
            await transport.record(log, outcome: .failed(.notConfigured, httpStatus: nil))
            throw ModelError.notConfigured
        }

        let model = spec.model(request.model)
        let budget = await environment.budget(spec.id)
        let reservation: UsageLedger.Reservation
        do {
            reservation = try await environment.ledger.reserve(
                provider: spec.id, locality: spec.locality, price: model?.price, budget: budget.limit, overridden: budget.overridden,
                inputTokens: UsageLedger.inputTokenCeiling(request), maxOutputTokens: outputCap)
        } catch let error as ModelError {
            let outcome: ActivityEntry.Outcome
            switch error {
            case .overBudget: outcome = .overBudget
            case .blocked(let refusal): outcome = .blocked(refusal)
            default: outcome = .failed(AILog.ErrorKind(error), httpStatus: nil)
            }
            await transport.record(log, outcome: outcome)
            throw error
        }

        let attempts = 1 + (request.background ? 0 : Self.foregroundRetries)
        var lastStatus: Int?
        var lastError: Error?
        // Set when the failure that ends the request was already logged as its own attempt.
        var logged = false
        do {
            for attempt in 1...attempts {
                try Task.checkCancellation()
                // The scene state is read live right before each attempt, after any backoff wait, and
                // the attempt is logged with the state it really runs in.
                let foreground = await environment.inForeground()
                let livePurpose = foreground ? purpose : await transport.live(purpose)
                if let lastError {
                    // A retry asks the gate again first: a feature without background use is refused.
                    if let refusal = await transport.refusal(for: request.model, purpose: livePurpose) {
                        log.attempt = attempt
                        log.background = request.background || !foreground
                        log.time = environment.now()
                        throw ModelError.blocked(refusal)
                    }
                    // Retries are for the foreground only (§4.6). The app left during the wait: the
                    // request ends with the failure already logged, and nothing more is sent.
                    guard foreground else {
                        logged = true
                        throw lastError
                    }
                }
                log.attempt = attempt
                log.background = request.background || !foreground
                log.time = environment.now()
                let response = try await transport.open(wireRequest, purpose: livePurpose)
                // Every way out of this attempt, error or not, stops the response.
                defer { response.cancel() }
                lastStatus = response.status
                guard (200..<300).contains(response.status) else {
                    let body = await response.collect()
                    let retryAfter = ProviderErrors.retryAfter(response.header("retry-after"), now: environment.now())
                    let error = ProviderErrors.error(status: response.status, retryAfter: retryAfter, body: body)
                    let delay = retryAfter ?? Double(1 << (attempt - 1))
                    // Retries run only while the app is in the foreground, read live each time.
                    if attempt < attempts, Self.retryableStatuses.contains(response.status), delay <= environment.maximumRetryDelay,
                       await environment.inForeground() {
                        await transport.record(log, outcome: .failed(AILog.ErrorKind(error), httpStatus: response.status))
                        AILog.notice(.transport, "retrying", .status(response.status), .count(attempt))
                        lastError = error
                        try await environment.sleep(delay)
                        continue
                    }
                    throw error
                }
                // Streaming has begun: from here on nothing is retried, so no text is sent twice.
                let stop = try await stream(response, decoder: &decoder, into: pipe)
                let cost = await environment.ledger.settle(reservation, usage: decoder.reportedUsage)
                await transport.record(log, usage: decoder.reportedUsage, cost: cost,
                                       worstCase: decoder.reportedUsage == nil && cost > 0, outcome: .completed(.init(stop)))
                return
            }
        } catch {
            let mapped = Task.isCancelled ? CancellationError() : HTTPStream.map(error)
            let cost = await environment.ledger.release(reservation, reportedUsage: decoder.reportedUsage)
            let outcome: ActivityEntry.Outcome
            switch mapped {
            case is CancellationError: outcome = .cancelled
            case ModelError.blocked(let refusal): outcome = .blocked(refusal)
            default: outcome = .failed(AILog.ErrorKind(mapped), httpStatus: lastStatus)
            }
            if !logged {
                await transport.record(log, usage: decoder.reportedUsage, cost: cost, worstCase: false, outcome: outcome)
            }
            AILog.notice(.transport, "request ended", .error(AILog.ErrorKind(mapped)), .status(lastStatus ?? 0))
            throw mapped
        }
    }

    /// Parses the body as server-sent events and forwards model events as they arrive. The response
    /// is stopped on every way out: the end, a parser or decoder error, or cancellation.
    private func stream(_ response: HTTPStreamResponse, decoder: inout any ModelStreamDecoder,
                        into pipe: EventPipe<ModelEvent>) async throws -> StopReason {
        defer { response.cancel() }
        var parser = ServerSentEventParser()
        var stop = StopReason.complete
        // Waits while the reader is behind, so the body is read no faster than events are taken.
        func forward(_ events: [ModelEvent]) async throws {
            for event in events {
                if case .finished(let reason) = event { stop = reason }
                try await pipe.send(event)
            }
        }
        try await withTaskCancellationHandler {
            for try await chunk in response.body {
                try Task.checkCancellation()
                let events: [ServerSentEvent]
                do { events = try parser.feed(chunk) } catch { throw ModelError.invalidResponse }
                for event in events { try await forward(try decoder.decode(event)) }
                if decoder.isFinished { break }
            }
            try Task.checkCancellation()
            try await forward(try decoder.finish())
        } onCancel: {
            response.cancel()
        }
        return stop
    }
}

/// Builds and opens requests for one provider: the endpoint from config, the gate, the key and the headers.
struct ProviderTransport: Sendable {
    let spec: ProviderSpec
    let environment: TransportEnvironment

    /// Header names a config may not set, so a key can never come from a config file (§4.4).
    static let forbiddenConfigHeaders: Set<String> = ["authorization", "x-api-key", "cookie", "proxy-authorization", "host",
                                                      "content-length"]

    func url(for path: String) -> URL? {
        guard let base = spec.baseURL else { return nil }
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text + "/" + path)
    }

    func refusal(for model: String?, purpose: OutboundGate.Purpose) async -> OutboundRefusal? {
        guard let url = url(for: "") else { return .hostNotInConfig }
        return await environment.gate.check(provider: spec, url: url, purpose: await live(purpose))
    }

    /// The purpose as it stands now: a request whose app has moved to the background counts as a
    /// background request, whatever it was when it was made.
    func live(_ purpose: OutboundGate.Purpose) async -> OutboundGate.Purpose {
        guard await !environment.inForeground() else { return purpose }
        switch purpose {
        case .setup: return .setup(background: true)
        case .feature(let feature, _, let sources): return .feature(feature, background: true, sources: sources)
        }
    }

    /// Checks the gate for this exact request, adds the key saved for this exact origin, and opens it.
    func open(_ wire: WireRequest, purpose: OutboundGate.Purpose) async throws -> HTTPStreamResponse {
        guard let url = url(for: wire.path), let origin = KeyOrigin(url: url) else { throw ModelError.blocked(.hostNotInConfig) }
        if let refusal = await environment.gate.check(provider: spec, url: url, purpose: await live(purpose)) {
            throw ModelError.blocked(refusal)
        }
        var request = URLRequest(url: url)
        request.httpMethod = wire.method.rawValue
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (name, value) in wire.headers where !Self.forbiddenConfigHeaders.contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if spec.auth != .none {
            let key: APIKey?
            do {
                // The origin of the address this request goes to, not of the config: a key entered for
                // another scheme, host or port is never sent.
                key = try environment.credentials.key(provider: spec.id, origin: origin)
            } catch {
                throw ModelError.notConfigured
            }
            guard let key else {
                if case .savedForOtherOrigin = (try? environment.credentials.status(provider: spec.id, origin: origin)) ?? .none {
                    throw ModelError.blocked(.keyNotForHost)
                }
                throw ModelError.notConfigured
            }
            switch spec.auth {
            case .xAPIKey: request.setValue(key.secret, forHTTPHeaderField: "x-api-key")
            case .bearer: request.setValue("Bearer \(key.secret)", forHTTPHeaderField: "Authorization")
            case .none: break
            }
        }
        request.httpBody = wire.body
        return try await HTTPStream.open(request, options: environment.session)
    }

    func entry(model: String?, feature: String, purpose: ActivityEntry.Purpose, background: Bool, passageCount: Int) -> ActivityEntry {
        ActivityEntry(time: environment.now(), provider: spec.id, host: spec.host, model: model, feature: feature, purpose: purpose,
                      locality: spec.locality, background: background, attempt: 1, passageCount: passageCount, outcome: .cancelled)
    }

    func record(_ entry: ActivityEntry, usage: TokenUsage? = nil, cost: Double? = nil, worstCase: Bool = false,
                outcome: ActivityEntry.Outcome) async {
        var entry = entry
        entry.id = UUID()
        entry.inputTokens = usage?.inputTokens
        entry.outputTokens = usage?.outputTokens
        entry.costUSD = cost
        entry.costIsWorstCase = worstCase
        entry.outcome = outcome
        await environment.activity.record(entry)
    }
}
#endif
