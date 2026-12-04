import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

private func text(_ events: [ModelEvent]) -> String {
    events.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
}

/// Finding 1: a saved key is sent only to the exact origin it was entered for.
@Suite struct KeyOriginTransportTests {
    private func send(keyFor saved: KeyOrigin, baseURL: String, host: String, kind: String = "anthropic") async throws -> (Error?, Rig) {
        let rig = Rig(host: host, replies: [.sse(try fixture(kind == "anthropic" ? "anthropic-text.sse" : "openai-text.sse"))])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: kind == "anthropic" ? "anthropic" : "openai",
                                 origin: saved, accessibility: .whenUnlockedThisDeviceOnly)
        let spec: ProviderSpec
        if kind == "anthropic" {
            var anthropic = try anthropicSpec(host: host)
            anthropic.baseURL = URL(string: baseURL)
            spec = anthropic
        } else {
            spec = try openAISpec(baseURL: baseURL)
        }
        let (_, error) = await drain(rig.provider(spec).send(askRequest(model: kind == "anthropic" ? "claude-sonnet-5-5" : "chat-model")))
        return (error, rig)
    }

    @Test func aPortChangeNeedsTheKeyAgain() async throws {
        let host = uniqueHost()
        let (error, rig) = try await send(keyFor: try origin(host), baseURL: "https://\(host):8443", host: host)
        #expect(error as? ModelError == .blocked(.keyNotForHost))
        #expect(rig.server.requests.isEmpty)
    }

    /// The Mac on the home network may use plain http, so the gate lets it through; the key saved
    /// for https must still never go out in plaintext.
    @Test func anHTTPSToHTTPChangeNeverSendsTheKeyInPlaintext() async throws {
        let host = uniqueHost("local")
        let (error, rig) = try await send(keyFor: try origin(host), baseURL: "http://\(host)/v1", host: host, kind: "openai")
        #expect(error as? ModelError == .blocked(.keyNotForHost))
        #expect(rig.server.requests.isEmpty)
        // The same key on https still works (a fresh host, so each stub server has its own).
        let other = uniqueHost("local")
        let (sameError, sameRig) = try await send(keyFor: try origin(other), baseURL: "https://\(other)/v1", host: other, kind: "openai")
        #expect(sameError == nil)
        #expect(sameRig.server.requests.first?.header("authorization") == "Bearer \(syntheticKey)")
    }

    @Test func theDefaultPortWrittenOrNotIsTheSameOrigin() async throws {
        let host = uniqueHost()
        let (error, rig) = try await send(keyFor: try origin(host, port: 443), baseURL: "https://\(host)", host: host)
        #expect(error == nil)
        #expect(rig.server.requests.first?.header("x-api-key") == syntheticKey)
        let second = uniqueHost()
        let (other, otherRig) = try await send(keyFor: try origin(second), baseURL: "https://\(second):443", host: second)
        #expect(other == nil)
        #expect(otherRig.server.requests.count == 1)
    }
}

/// Finding 3: the request sends the output cap the ledger reserved for.
@Suite struct OutputCapTransportTests {
    @Test func theReservationIsForTheCapTheBodySends() async throws {
        let host = uniqueHost()
        // A reply that reports no usage, so the reservation's worst case is what is counted.
        let body = #"data: {"choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
        let rig = Rig(host: host, replies: [.sse(body)])
        let spec = try openAISpec(baseURL: "https://\(host)/v1")
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "openai", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        var request = askRequest(model: "chat-model", maxOutput: 777)
        request.parameters = ["max_tokens": .number(100_000)]
        let (_, error) = await drain(rig.provider(spec).send(request))
        #expect(error == nil)
        let sent = try #require(rig.server.requests.first?.json)
        #expect(sent["max_completion_tokens"] == .number(777))
        #expect(sent["max_tokens"] == nil)
        let worst = UsageLedger.worstCase(price: ModelPrice(input: 2, output: 10), inputTokens: UsageLedger.inputTokenCeiling(request),
                                          maxOutputTokens: 777)
        let spent = await rig.ledger.spending(provider: "openai")
        #expect(abs(spent - worst) < 1e-12)
    }
}

/// Finding 6: every way out of a stream stops the HTTP response.
@Suite struct ResponseCancelTests {
    @Test func aDecoderErrorStopsTheResponse() async throws {
        let host = uniqueHost()
        let broken = "event: message_start\ndata: {not json\n\n"
        let rig = Rig(host: host, replies: [StubReply(chunks: [Data(broken.utf8)], hang: true)])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let (_, error) = await drain(rig.provider(try anthropicSpec(host: host)).send(askRequest()))
        #expect(error as? ModelError == .invalidResponse)
        let server = rig.server
        await eventually { server.stops > 0 }
        #expect(rig.server.stops == 1)
        #expect(await rig.ledger.openReservationCount == 0)
    }

    @Test func aParserErrorStopsTheResponse() async throws {
        let host = uniqueHost()
        // One event split over many data lines, larger than the event limit, on a connection left open.
        let line = "data: " + String(repeating: "x", count: 1 << 16) + "\n"
        let chunks = Array(repeating: Data(line.utf8), count: (ServerSentEventParser.maximumEventBytes >> 16) + 2)
        let rig = Rig(host: host, replies: [StubReply(chunks: chunks, hang: true)])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let (_, error) = await drain(rig.provider(try anthropicSpec(host: host)).send(askRequest()))
        #expect(error as? ModelError == .invalidResponse)
        let server = rig.server
        await eventually { server.stops > 0 }
        #expect(rig.server.stops == 1)
    }
}

/// Finding 6: a response that gets too far ahead of its reader fails instead of buffering without end.
@Suite struct BodyBufferTests {
    @Test func theBufferCountsWhatTheReaderHasNotTaken() {
        let buffer = BodyBuffer(limit: 1_000)
        #expect(buffer.arrived(600))
        #expect(buffer.arrived(400))
        #expect(!buffer.arrived(1))
        buffer.taken(601)
        #expect(buffer.pendingBytes == 400)
        #expect(buffer.arrived(600))
    }

    @Test func aReaderThatFallsBehindFailsTheResponse() async throws {
        let host = uniqueHost()
        let chunks = Array(repeating: Data(repeating: 0x61, count: 512), count: 16)
        let server = StubServer(host: host, replies: [StubReply(chunks: chunks, hang: true)])
        var request = URLRequest(url: try #require(URL(string: "https://\(host)/stream")))
        request.httpMethod = "GET"
        let options = SessionOptions(idleTimeout: 10, totalTimeout: 30, protocolClasses: { [StubURLProtocol.self] },
                                     maximumBufferedBytes: 2_048)
        let response = try await HTTPStream.open(request, options: options)
        // Read nothing until the stub has sent everything, 8 KiB against a 2 KiB limit.
        await eventually { server.stops > 0 }
        var received = 0
        var failure: Error?
        do {
            for try await chunk in response.body { received += chunk.count }
        } catch {
            failure = error
        }
        #expect(failure as? ModelError == .responseTooLarge)
        #expect(received <= 2_048 + 512)
        #expect(server.stops == 1)
    }

    /// Taking chunks frees room: a reader that keeps up can read far more than the limit.
    @Test func aReaderThatKeepsUpIsNotLimited() async throws {
        let buffer = BodyBuffer(limit: 1_024)
        var continuation: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error> { continuation = $0 }
        var iterator = HTTPBody(stream: stream, buffer: buffer).makeAsyncIterator()
        var received = 0
        for _ in 0..<64 {
            #expect(buffer.arrived(512))
            continuation?.yield(Data(repeating: 0x61, count: 512))
            received += try await iterator.next()?.count ?? 0
        }
        continuation?.finish()
        #expect(try await iterator.next() == nil)
        #expect(received == 64 * 512)
        #expect(buffer.pendingBytes == 0)
    }
}

/// Finding 8: setup and its retries never start once the app is in the background.
@Suite struct ForegroundRecheckTests {
    private func environment(_ rig: Rig, inForeground: @escaping @MainActor @Sendable () -> Bool) -> TransportEnvironment {
        let base = rig.environment
        return TransportEnvironment(credentials: base.credentials, ledger: base.ledger, activity: base.activity, gate: base.gate,
                                    session: base.session, budget: base.budget, sleep: base.sleep, now: base.now,
                                    maximumRetryDelay: base.maximumRetryDelay, inForeground: inForeground)
    }

    @Test func aTestPromptIsRefusedInTheBackground() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let setup = ProviderSetup(environment: environment(rig) { false })
        let result = await drain(setup.testPrompt(try anthropicSpec(host: host), model: "claude-sonnet-5-5"))
        #expect(result.error as? ModelError == .blocked(.setupNotForeground))
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.ledger.openReservationCount == 0)
        await #expect(throws: ModelError.blocked(.setupNotForeground)) {
            _ = try await setup.testKey(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
    }

    /// The test prompt was started in the foreground; the app moves to the background after the
    /// first attempt fails. No retry starts.
    @Test func noSetupRetryAfterTheAppMovesToTheBackground() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let server = rig.server
        let setup = ProviderSetup(environment: environment(rig) { server.requests.isEmpty })
        let result = await drain(setup.testPrompt(try anthropicSpec(host: host), model: "claude-sonnet-5-5"))
        #expect(result.error as? ModelError == .server(status: 503))
        #expect(rig.server.requests.count == 1)
        #expect(rig.sleeps.values.isEmpty)
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// The gate is asked again before each retry: if the app moved to the background during the
    /// wait, a feature without background use is refused before anything is sent.
    @Test func theGateSeesTheLiveStateBeforeARetry() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let slept = rig.sleeps
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig) { slept.values.isEmpty })
        let (_, error) = await drain(provider.send(askRequest()))
        #expect(error as? ModelError == .blocked(.backgroundNotAllowed))
        #expect(rig.server.requests.count == 1)
    }
}

/// Finding 9: a huge `retry-after` is clamped and never traps.
@Suite struct RetryAfterClampTests {
    @Test func hugeValuesAreClamped() {
        let now = Date(timeIntervalSince1970: 1_764_720_000)
        #expect(ProviderErrors.retryAfter("1e300", now: now) == ProviderErrors.maximumRetryAfter)
        #expect(ProviderErrors.retryAfter("99999999999999999999999", now: now) == ProviderErrors.maximumRetryAfter)
        #expect(ProviderErrors.retryAfter("Fri, 31 Dec 9999 23:59:59 GMT", now: now) == ProviderErrors.maximumRetryAfter)
        #expect(ProviderErrors.retryAfter("30", now: now) == 30)
        #expect(ProviderErrors.waitDescription(1e300) == "in 24 hours")
        #expect(ProviderErrors.waitDescription(.infinity) == "in 24 hours")
        #expect(ProviderErrors.waitDescription(.nan) == "in 24 hours")
        #expect(ProviderErrors.waitDescription(-5) == "in 0 seconds")
        #expect(ProviderErrors.waitDescription(1) == "in 1 second")
        #expect(ProviderErrors.waitDescription(29.2) == "in 30 seconds")
        #expect(ProviderErrors.waitDescription(300) == "in 5 minutes")
        #expect(ProviderErrors.waitDescription(7_200) == "in 2 hours")
    }

    @Test func aHugeRetryAfterFailsAtOnceWithoutTrapping() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(429, "{}", headers: ["retry-after": "1e300"])])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let (_, error) = await drain(rig.provider(try anthropicSpec(host: host)).send(askRequest()))
        #expect(error as? ModelError == .rateLimited(retryAfter: ProviderErrors.maximumRetryAfter))
        #expect(rig.server.requests.count == 1)
    }
}
