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
    /// Whether the app is in the foreground right now, read on the main actor. It is read for every
    /// attempt, retries included, as the last step before the request starts (`ProviderTransport.open`):
    /// after the session and its task are created, one synchronous main-actor step reads it, takes the
    /// gate's verdict for that state, records it for the activity log and starts the task, or cancels
    /// the unstarted task when the verdict refuses. No await sits between that read and the start, so
    /// the app cannot move to the background in between. A request made in the foreground whose app
    /// has since moved to the background is checked as a background request, so setup stops, a feature
    /// without background use is refused and no retry starts. Every attempt and every refusal is logged
    /// with the state its decision read.
    public var inForeground: @MainActor @Sendable () -> Bool

    public init(credentials: any CredentialStore, ledger: UsageLedger, activity: ActivityLog, gate: OutboundGate,
                session: SessionOptions = SessionOptions(),
                budget: @escaping @Sendable (String) async -> (limit: Double?, overridden: Bool),
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(min(max(0, $0), 86_400) * 1_000_000_000)) },
                now: @escaping @Sendable () -> Date = { Date() }, maximumRetryDelay: TimeInterval = 20,
                inForeground: @escaping @MainActor @Sendable () -> Bool = { true }) {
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
    /// one line and one event (`ServerSentEventParser`) and hands over events one at a time, and the
    /// decoder at most `WireLimits.maximumPendingToolCalls` tool calls still arriving, within
    /// `WireLimits.maximumToolCallBytes`.
    func send(_ request: ModelRequest, setup: Bool) -> AsyncThrowingStream<ModelEvent, Error> {
        EventPipe<ModelEvent>.stream(limit: StreamLimits.maximumQueuedEventBytes, size: { $0.retainedBytes }) { pipe in
            try await run(request, setup: setup, into: pipe)
        }
    }

    private func run(_ original: ModelRequest, setup: Bool, into pipe: EventPipe<ModelEvent>) async throws {
        let purpose: OutboundGate.Purpose = setup
            ? .setup(background: original.background)
            : .feature(original.feature, background: original.background, sources: original.sources)
        let transport = ProviderTransport(spec: spec, environment: environment)
        var log = transport.entry(model: original.model, feature: setup ? "setup" : original.feature.rawValue,
                                  purpose: setup ? .setup : .feature, background: original.background,
                                  passageCount: original.passageCount)
        let path = switch wire {
        case .anthropicMessages: AnthropicMessagesWire.messagesPath
        case .openAIChatCompletions: OpenAIChatWire.chatPath
        }
        // Take the policy snapshot before fitting the prompt or reserving usage. A refusal
        // must reach the router even when the request also exceeds the model's context.
        // The first attempt reuses this snapshot and checks its revision again before sending.
        let snapshot = await transport.verdicts(for: path, purpose: purpose)
        let upFront = await transport.refusal(snapshot)
        if let refusal = upFront.refusal {
            log.background = original.background || !upFront.foreground
            await transport.record(log, outcome: .blocked(refusal))
            throw ModelError.blocked(refusal)
        }

        let model = spec.model(original.model)
        let request: ModelRequest
        if spec.usesLocalContextBudget {
            let context = model?.capabilities.contextTokens ?? ProviderSpec.defaultLocalContext
            guard let fitted = Self.fit(original, context: context) else {
                log.background = original.background || !upFront.foreground
                log.passageCount = 0
                await transport.record(log, outcome: .failed(.contextTooLong, httpStatus: nil))
                throw ModelError.contextTooLong
            }
            request = fitted
        } else {
            request = original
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
                log.attempt = attempt
                log.time = environment.now()
                // The gate, the key and the scene state are all decided in `open`, whose last step
                // reads the state and starts the request in one synchronous main-actor step. A retry
                // is for the foreground only (§4.6), and that is part of the same final decision.
                // The first attempt uses the snapshot taken above; a retry takes its own. Either way
                // the last step refuses a snapshot whose policy revision is no longer current. A retry's
                // snapshot is still bound to the revision `spec` was read under, not the latest one
                // (`ProviderSpec.catalogRevision`): a model list changed since this provider and model
                // were chosen refuses the retry with `policyChanged`, so a removed model is never sent to.
                var foreground = true
                let response: HTTPStreamResponse
                do {
                    response = try await transport.open(wireRequest, purpose: purpose, verdicts: attempt == 1 ? snapshot : nil,
                                                        foregroundOnly: lastError != nil, observedForeground: &foreground)
                } catch is ProviderTransport.ForegroundRequired {
                    // The app left before the retry was issued: the request ends with the failure
                    // already logged, and nothing more is sent.
                    logged = true
                    throw lastError ?? CancellationError()
                } catch {
                    log.background = request.background || !foreground
                    throw error
                }
                log.background = request.background || !foreground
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

    /// Reserve space for output and the full system message. If necessary, drop history
    /// first. Only requests with owner text and no passages can have their final message
    /// shortened. Requests with tool messages are sent whole or refused.
    private static func fit(_ original: ModelRequest, context: Int) -> ModelRequest? {
        guard context > 0 else { return nil }
        let inputBudget = context - max(1, original.maxOutputTokens)
        guard inputBudget > 0 else { return nil }
        if UsageLedger.inputTokenCeiling(original) <= inputBudget { return original }
        guard original.tools.isEmpty, let last = original.messages.last, last.role == .user,
              original.messages.allSatisfy({ message in
                  message.parts.allSatisfy { part in
                      if case .text = part { return true }
                      return false
                  }
              }) else { return nil }

        var request = original
        request.messages = [last]
        if UsageLedger.inputTokenCeiling(request) <= inputBudget { return request }

        guard original.passageCount == 0, original.sources == .ownerTextOnly else { return nil }
        request.messages = [.user("")]
        let fixedInput = UsageLedger.inputTokenCeiling(request)
        guard inputBudget > fixedInput else { return nil }
        var remaining = inputBudget - fixedInput
        let suffix = last.text.reversed().prefix { character in
            let bytes = character.utf8.count
            guard bytes <= remaining else { return false }
            remaining -= bytes
            return true
        }
        guard !suffix.isEmpty else { return nil }
        request.messages = [.user(String(suffix.reversed()))]
        return request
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
            reading: for try await chunk in response.body {
                try Task.checkCancellation()
                // One event at a time: each is decoded and forwarded, waiting for the reader, before
                // the next is parsed, so a chunk of many small events is never held as events at once.
                var index = chunk.startIndex
                while true {
                    let event: ServerSentEvent?
                    do { event = try parser.next(in: chunk, from: &index) } catch { throw ModelError.invalidResponse }
                    guard let event else { break }
                    try await forward(try decoder.decode(event))
                    if decoder.isFinished { break reading }
                }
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

    /// One snapshot of the gate for this exact request: its verdicts in both scene states, from the
    /// switches, model list and Private marks read once, with the policy revision they were read at.
    func verdicts(for path: String, purpose: OutboundGate.Purpose) async -> OutboundGate.Verdicts {
        guard let url = url(for: path) else {
            return OutboundGate.Verdicts(foreground: .hostNotInConfig, background: .hostNotInConfig, revision: environment.gate.revision(),
                                         holds: environment.gate.holds())
        }
        return await environment.gate.verdicts(provider: spec, url: url, purpose: purpose)
    }

    /// The gate's up-front check, before anything is reserved: the refusal, if any, and the scene
    /// state its decision read. The state is read, the snapshot checked to be current and the verdict
    /// for the state taken in one synchronous main-actor step, so a refusal is logged with the state
    /// that caused it.
    func refusal(_ verdicts: OutboundGate.Verdicts) async -> (refusal: OutboundRefusal?, foreground: Bool) {
        let inForeground = environment.inForeground
        let gate = environment.gate
        return await MainActor.run {
            let foreground = inForeground()
            if case .refused(let refusal) = Self.decide(verdicts, current: gate.isCurrent(verdicts), foreground: foreground,
                                                        foregroundOnly: false) {
                return (refusal, foreground)
            }
            return (nil, foreground)
        }
    }

    /// Thrown by `open` for a request that may run only in the foreground, such as a retry, when the
    /// app is not in the foreground at the final decision. Nothing was sent.
    struct ForegroundRequired: Error {}

    /// What the final decision allows.
    enum Outcome: Sendable, Equatable {
        case send
        case refused(OutboundRefusal)
        /// A foreground-only request, such as a retry, while the app is in the background.
        case foregroundRequired
        case cancelled
    }

    /// The final decision for a scene state, from the gate's verdicts: synchronous, so the caller
    /// can read the state, decide and start the request with no await in between. `current` is
    /// whether the verdicts' policy revision is still the gate's; a stale snapshot is refused, so no
    /// decision rests on a permission withdrawn since it was read. It logs the refusal it returns.
    static func decide(_ verdicts: OutboundGate.Verdicts, current: Bool, foreground: Bool, foregroundOnly: Bool) -> Outcome {
        guard current else {
            AILog.notice(.gate, "request refused", .refusal(.policyChanged))
            return .refused(.policyChanged)
        }
        if let refusal = verdicts.refusal(inForeground: foreground) {
            AILog.notice(.gate, "request refused", .refusal(refusal))
            return .refused(refusal)
        }
        if foregroundOnly, !foreground {
            AILog.notice(.transport, "retry not started in the background")
            return .foregroundRequired
        }
        return .send
    }

    private static func check(_ outcome: Outcome) throws {
        switch outcome {
        case .send: return
        case .refused(let refusal): throw ModelError.blocked(refusal)
        case .foregroundRequired: throw ForegroundRequired()
        case .cancelled: throw CancellationError()
        }
    }

    /// `open(_:purpose:foregroundOnly:observedForeground:)` without the observed state.
    func open(_ wire: WireRequest, purpose: OutboundGate.Purpose) async throws -> HTTPStreamResponse {
        var foreground = true
        return try await open(wire, purpose: purpose, observedForeground: &foreground)
    }

    /// Checks the gate for this exact request, adds the key saved for this exact origin, and opens it.
    ///
    /// The gate's verdicts for both scene states come from one snapshot: `verdicts` when the caller
    /// already took it for this request, otherwise one taken now. Then the scene state is read and
    /// the verdict for it applied before the key is read, so a request refused in the state it is in
    /// is refused, and logged, as that refusal and never masked by a missing key. Then the key is
    /// added and the session and its task are created, unstarted. The last step is one synchronous
    /// main-actor operation: it reads the scene state, checks the snapshot's policy revision is still
    /// current (refusing with `policyChanged` when not), takes the verdict for that state (with
    /// `foregroundOnly`, the background never sends), logs a refusal, and starts the task, or cancels
    /// it unstarted. No await sits between that read and the start. A refusal is never retried.
    /// `observedForeground` is set to the state the request was decided on, for the activity log,
    /// whether it was sent or refused.
    func open(_ wire: WireRequest, purpose: OutboundGate.Purpose, verdicts snapshot: OutboundGate.Verdicts? = nil,
              foregroundOnly: Bool = false, observedForeground: inout Bool) async throws -> HTTPStreamResponse {
        let inForeground = environment.inForeground
        guard let url = url(for: wire.path), let origin = KeyOrigin(url: url) else {
            observedForeground = await inForeground()
            throw ModelError.blocked(.hostNotInConfig)
        }
        var request = URLRequest(url: url)
        request.httpMethod = wire.method.rawValue
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (name, value) in wire.headers where !Self.forbiddenConfigHeaders.contains(name.lowercased()) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = wire.body
        let gate = environment.gate
        let verdicts: OutboundGate.Verdicts
        if let snapshot { verdicts = snapshot } else { verdicts = await gate.verdicts(provider: spec, url: url, purpose: purpose) }
        // Refused in the state the app is in now: decided before the key is read or a task created.
        let (earlyForeground, early) = await MainActor.run { () -> (Bool, Outcome) in
            let foreground = inForeground()
            return (foreground, Self.decide(verdicts, current: gate.isCurrent(verdicts), foreground: foreground,
                                            foregroundOnly: foregroundOnly))
        }
        guard early == .send else {
            observedForeground = earlyForeground
            try Self.check(early)
            throw CancellationError()
        }
        do {
            try addKey(to: &request, origin: origin)
        } catch {
            observedForeground = await inForeground()
            throw error
        }
        let prepared = HTTPStream.prepare(request, options: environment.session)
        // The final decision: read the state, decide, log and start, in one synchronous step.
        let (foreground, outcome) = await MainActor.run { () -> (Bool, Outcome) in
            let foreground = inForeground()
            var outcome = Self.decide(verdicts, current: gate.isCurrent(verdicts), foreground: foreground, foregroundOnly: foregroundOnly)
            if outcome == .send, Task.isCancelled { outcome = .cancelled }
            if outcome == .send { prepared.resume() } else { prepared.cancel() }
            return (foreground, outcome)
        }
        observedForeground = foreground
        try Self.check(outcome)
        return try await prepared.response()
    }

    /// Adds the key saved for exactly this origin, or throws when there is none.
    private func addKey(to request: inout URLRequest, origin: KeyOrigin) throws {
        guard spec.auth != .none else { return }
        let key: APIKey?
        do {
            // The origin of the address this request goes to, not of the config: a key entered for
            // another scheme, host or port is never sent.
            key = try environment.credentials.key(provider: spec.id, origin: origin)
        } catch {
            throw ModelError.notConfigured
        }
        guard let key else {
            switch (try? environment.credentials.status(provider: spec.id, origin: origin)) ?? .none {
            case .savedForOtherOrigin, .mustBeEnteredAgain: throw ModelError.blocked(.keyNotForHost)
            case .none, .saved: break
            }
            throw ModelError.notConfigured
        }
        switch spec.auth {
        case .xAPIKey: request.setValue(key.secret, forHTTPHeaderField: "x-api-key")
        case .bearer: request.setValue("Bearer \(key.secret)", forHTTPHeaderField: "Authorization")
        case .none: break
        }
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
