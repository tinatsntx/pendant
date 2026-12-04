import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

// Repros for the third review of PR 18, kept as regression tests.

/// The app's scene state, changed by the test while a request runs.
final class SceneState: @unchecked Sendable {
    private let lock = NSLock()
    private var _foreground: Bool
    init(foreground: Bool = true) { _foreground = foreground }
    var foreground: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _foreground }
        set { lock.lock(); _foreground = newValue; lock.unlock() }
    }
}

private func environment(_ rig: Rig, scene: SceneState, sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil,
                         session: SessionOptions? = nil) -> TransportEnvironment {
    let base = rig.environment
    return TransportEnvironment(credentials: base.credentials, ledger: base.ledger, activity: base.activity, gate: base.gate,
                                session: session ?? base.session, budget: base.budget, sleep: sleep ?? base.sleep, now: base.now,
                                maximumRetryDelay: base.maximumRetryDelay, inForeground: { scene.foreground })
}

private let backgroundAllowed: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]

/// Finding 2: the foreground is read again after every backoff wait, right before each attempt.
@Suite struct RetryAfterBackoffTests {
    /// The reviewer's probe: the app moves to the background during the wait. Even for a feature
    /// that allows background use, no retry starts, and the attempt that ran is logged as foreground.
    @Test func noRetryStartsWhenTheAppLeavesDuringTheWait() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .afterFirstUnlockThisDeviceOnly)
        let scene = SceneState()
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, scene: scene, sleep: { _ in scene.foreground = false }))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .server(status: 503))
        #expect(rig.server.requests.count == 1)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.attempt) == [1])
        #expect(entries.map(\.background) == [false])
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// Each attempt is logged with the state it really ran in: a request made as foreground while
    /// the app is already in the background is a background request.
    @Test func eachAttemptLogsItsRealState() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .afterFirstUnlockThisDeviceOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, scene: SceneState(foreground: false)))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(await rig.activity.entries().map(\.background) == [true])
    }

    /// Still in the foreground after the wait: the retry runs, and both attempts are foreground.
    @Test func aForegroundRetryStillRuns() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .afterFirstUnlockThisDeviceOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, scene: SceneState()))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(rig.server.requests.count == 2)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.attempt) == [1, 2])
        #expect(entries.map(\.background) == [false, false])
    }
}

/// Finding 3: decoded events wait for their reader. A reader that stops taking them holds the parser
/// back, so the body fills its buffer and the response fails and is stopped, instead of the events
/// queueing in memory without end.
@Suite struct SlowReaderTests {
    @Test func aReaderThatStopsReadingFailsTheResponse() async throws {
        let host = uniqueHost()
        // 128 chunks of eight 1 KiB text events: 1 MiB of text, far past every buffer below.
        let event = #"event: content_block_delta"# + "\n" +
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":""# + String(repeating: "k", count: 1_024) + "\"}}\n\n"
        let start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5,\"output_tokens\":1}}}\n\n" +
            "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n"
        let chunk = Data(String(repeating: event, count: 8).utf8)
        let rig = Rig(host: host, replies: [StubReply(chunks: [Data(start.utf8)] + Array(repeating: chunk, count: 128), hang: true)])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host), accessibility: .whenUnlockedThisDeviceOnly)
        let session = SessionOptions(idleTimeout: 10, totalTimeout: 30, protocolClasses: { [StubURLProtocol.self] },
                                     maximumBufferedBytes: 256 << 10)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, scene: SceneState(), session: session))
        let stream = provider.send(askRequest())
        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first != nil)
        // The reader stops. The response is stopped once the body buffer is full.
        let server = rig.server
        await eventually { server.stops > 0 }
        #expect(server.stops == 1)
        var received = 0
        var failure: Error?
        do {
            while let next = try await iterator.next() { if case .text(let text) = next { received += text.utf8.count } }
        } catch {
            failure = error
        }
        #expect(failure as? ModelError == .responseTooLarge)
        #expect(received < 512 << 10, "received \(received)")
        #expect(await rig.ledger.openReservationCount == 0)
    }
}
