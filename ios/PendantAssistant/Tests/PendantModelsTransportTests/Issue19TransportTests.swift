import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

// Repros for issue 19, kept as regression tests. Each fails on 9f5298f and passes with the fix.

/// A switch the test arms once the first attempt has failed.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private let backgroundAllowed: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]

/// Finding 2: the foreground-only rule for retries is part of the final send decision, read live
/// after every await and right before the request is issued.
@Suite struct ForegroundRetryFinalDecisionTests {
    /// The reviewer's probe: the app leaves the foreground while the retry's policy lookup is
    /// awaited. The value read before that await said foreground; no retry may start.
    @Test func theAppLeavesDuringTheRetrysPolicyLookup() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .afterFirstUnlockThisDeviceOnly)
        let scene = SceneState()
        let waited = Flag()
        let base = rig.environment
        let environment = TransportEnvironment(
            credentials: base.credentials, ledger: base.ledger, activity: base.activity,
            gate: OutboundGate(policies: {
                // The policy lookup of the retry: the app moves to the background meanwhile.
                if waited.isSet { scene.foreground = false }
                return backgroundAllowed
            }, marks: FixedPrivacyMarks(privateIDs: [])),
            session: base.session, budget: base.budget, sleep: { _ in waited.set() }, now: base.now,
            maximumRetryDelay: base.maximumRetryDelay, inForeground: { scene.foreground })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: environment)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .server(status: 503))
        #expect(rig.server.requests.count == 1)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.attempt) == [1])
        #expect(entries.map(\.background) == [false])
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// The app leaves while the retry reads its key, after the gate's last await: the state is read
    /// again right before the request is issued, and the retry does not start.
    @Test func theAppLeavesWhileTheRetryReadsItsKey() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        let scene = SceneState()
        let waited = Flag()
        let store = KeyReadHook(onRead: { if waited.isSet { scene.foreground = false } })
        try store.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                       accessibility: .afterFirstUnlockThisDeviceOnly)
        let base = rig.environment
        let environment = TransportEnvironment(
            credentials: store, ledger: base.ledger, activity: base.activity, gate: base.gate,
            session: base.session, budget: base.budget, sleep: { _ in waited.set() }, now: base.now,
            maximumRetryDelay: base.maximumRetryDelay, inForeground: { scene.foreground })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: environment)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .server(status: 503))
        #expect(rig.server.requests.count == 1)
        #expect(await rig.activity.entries().map(\.background) == [false])
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// The first attempt is logged with the state read right before it was issued.
    @Test func theFirstAttemptLogsTheStateReadLast() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .afterFirstUnlockThisDeviceOnly)
        let scene = SceneState()
        // The up-front check reads the foreground; the app leaves while the send reads its key, after
        // the gate's snapshot and before the final decision. (Through 2900b44 the hook was the gate's
        // second policy lookup; each attempt now looks the switches up once.)
        let store = KeyReadHook(onRead: { scene.foreground = false })
        try store.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                       accessibility: .afterFirstUnlockThisDeviceOnly)
        let base = rig.environment
        let environment = TransportEnvironment(
            credentials: store, ledger: base.ledger, activity: base.activity, gate: base.gate,
            session: base.session, budget: base.budget, sleep: base.sleep, now: base.now,
            maximumRetryDelay: base.maximumRetryDelay, inForeground: { scene.foreground })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: environment)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(rig.server.requests.count == 1)
        #expect(await rig.activity.entries().map(\.background) == [true])
    }

    /// A feature without background use is refused when the app leaves during the send's own
    /// check: the gate is asked again with the state read last.
    @Test func aFeatureWithoutBackgroundUseIsRefusedWhenTheAppLeavesDuringTheCheck() async throws {
        let host = uniqueHost()
        let foregroundOnly: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true)]
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let scene = SceneState()
        // The app leaves while the send reads its key, after the gate's snapshot.
        let store = KeyReadHook(onRead: { scene.foreground = false })
        try store.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                       accessibility: .whenUnlockedThisDeviceOnly)
        let base = rig.environment
        let environment = TransportEnvironment(
            credentials: store, ledger: base.ledger, activity: base.activity, gate: base.gate,
            session: base.session, budget: base.budget, sleep: base.sleep, now: base.now,
            maximumRetryDelay: base.maximumRetryDelay, inForeground: { scene.foreground })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: environment)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.backgroundNotAllowed))
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().map(\.background) == [true])
        #expect(await rig.ledger.openReservationCount == 0)
    }
}

/// A key store that runs `onRead` whenever the transport reads a key.
private final class KeyReadHook: CredentialStore, @unchecked Sendable {
    let inner = InMemoryCredentialStore()
    let onRead: @Sendable () -> Void
    init(onRead: @escaping @Sendable () -> Void) { self.onRead = onRead }
    func save(_ key: APIKey, provider: String, origin: KeyOrigin, accessibility: KeyAccessibility) throws {
        try inner.save(key, provider: provider, origin: origin, accessibility: accessibility)
    }
    func key(provider: String, origin: KeyOrigin) throws -> APIKey? {
        onRead()
        return try inner.key(provider: provider, origin: origin)
    }
    func status(provider: String, origin: KeyOrigin) throws -> KeyStatus { try inner.status(provider: provider, origin: origin) }
    func remove(provider: String) throws { try inner.remove(provider: provider) }
    func changeAccessibility(provider: String, origin: KeyOrigin, to accessibility: KeyAccessibility) throws {
        try inner.changeAccessibility(provider: provider, origin: origin, to: accessibility)
    }
    func storedKeys() throws -> [String: KeyAccessibility] { try inner.storedKeys() }
    func restrictToUnlocked(provider: String) throws { try inner.restrictToUnlocked(provider: provider) }
}

/// Finding 1, end to end: a flood of empty tool calls fails with `responseTooLarge` and the
/// response is stopped.
@Suite struct ToolCallFloodTests {
    @Test func aFloodOfEmptyToolCallsStopsTheResponse() async throws {
        let host = uniqueHost()
        let spec = try openAISpec(baseURL: "https://\(host)/v1")
        let delta = (0..<200).map { index in
            #"data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":\#(index)}]}}]}"# + "\n\n"
        }.joined()
        let rig = Rig(host: host, replies: [StubReply(chunks: [Data(delta.utf8)], hang: true)])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "openai", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let result = await drain(rig.provider(spec).send(askRequest(model: "chat-model")))
        #expect(result.error as? ModelError == .responseTooLarge)
        let server = rig.server
        await eventually { server.stops > 0 }
        #expect(server.stops == 1)
        #expect(await rig.ledger.openReservationCount == 0)
    }
}
