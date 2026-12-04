import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

// Repros for the review of PR 20 (5ffa007), kept as regression tests. Each fails on 5ffa007 and
// passes with the fix.

private final class Arm: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

private let backgroundAllowed: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]
private let foregroundOnly: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true)]

/// An environment whose scene state the test controls. The session's protocol list is read while the
/// session and its task are created, which is after 5ffa007's last foreground read and before the
/// task is resumed, so `onSessionCreated` runs exactly in that window.
private func environment(_ rig: Rig, scene: SceneState, onSessionCreated: @escaping @Sendable () -> Void = {},
                         sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil) -> TransportEnvironment {
    let base = rig.environment
    return TransportEnvironment(
        credentials: base.credentials, ledger: base.ledger, activity: base.activity, gate: base.gate,
        session: SessionOptions(idleTimeout: 10, totalTimeout: 30, protocolClasses: {
            onSessionCreated()
            return [StubURLProtocol.self]
        }),
        budget: base.budget, sleep: sleep ?? base.sleep, now: base.now, maximumRetryDelay: base.maximumRetryDelay,
        inForeground: { scene.foreground })
}

/// Finding 1: the scene state is read, the gate's verdict for it taken, the attempt logged and the
/// task resumed in one synchronous step on the main actor, after the session and task are created.
@Suite struct SceneStateAtResumeTests {
    /// The reviewer's window: the app leaves while the retry's session and task are created. No
    /// retry starts, the unresumed task is cancelled, and the attempt that ran is logged as foreground.
    @Test func noRetryStartsWhenTheAppLeavesWhileTheTaskIsCreated() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: backgroundAllowed)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .afterFirstUnlockThisDeviceOnly)
        let scene = SceneState()
        let retrying = Arm()
        let env = environment(rig, scene: scene, onSessionCreated: { if retrying.isSet { scene.foreground = false } },
                              sleep: { _ in retrying.set() })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: env)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .server(status: 503))
        #expect(rig.server.requests.count == 1)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.attempt) == [1])
        #expect(entries.map(\.background) == [false])
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// A first attempt for a feature without background use: the app leaves while its task is
    /// created. It is refused for the state read last, nothing is sent, and it is logged as background.
    @Test func aForegroundOnlyFeatureIsRefusedWhenTheAppLeavesWhileTheTaskIsCreated() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let scene = SceneState()
        let env = environment(rig, scene: scene, onSessionCreated: { scene.foreground = false })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: env)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.backgroundNotAllowed))
        #expect(rig.server.requests.isEmpty)
        #expect(StubURLProtocol.strayRequests(to: host) == 0)
        #expect(await rig.activity.entries().map(\.background) == [true])
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// Setup ("Test key"): the app leaves while the task is created. Nothing is sent.
    @Test func setupIsRefusedWhenTheAppLeavesWhileTheTaskIsCreated() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(200, #"{"data":[{"id":"claude-sonnet-5-5"}]}"#)], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let scene = SceneState()
        let setup = ProviderSetup(environment: environment(rig, scene: scene, onSessionCreated: { scene.foreground = false }))
        await #expect(throws: ModelError.blocked(.setupNotForeground)) {
            _ = try await setup.testKey(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().map(\.background) == [true])
    }

    /// The state that stays foreground through the whole decision sends normally, logged as foreground.
    @Test func aRequestThatStaysInTheForegroundIsSent() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, scene: SceneState()))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(rig.server.requests.count == 1)
        #expect(await rig.activity.entries().map(\.background) == [false])
    }
}

/// Finding 5: a request refused because the app is already in the background is logged with the
/// state read at the decision, not as the foreground request it was made as.
@Suite struct RefusalsLogTheObservedStateTests {
    @Test func aSetupRequestRefusedInTheBackgroundIsLoggedAsBackground() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(200, #"{"data":[]}"#)], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let setup = ProviderSetup(environment: environment(rig, scene: SceneState(foreground: false)))
        await #expect(throws: ModelError.blocked(.setupNotForeground)) {
            _ = try await setup.testKey(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.background) == [true])
        #expect(entries.map(\.outcome) == [.blocked(.setupNotForeground)])
    }

    @Test func aTestPromptRefusedInTheBackgroundIsLoggedAsBackground() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let setup = ProviderSetup(environment: environment(rig, scene: SceneState(foreground: false)))
        let result = await drain(setup.testPrompt(try anthropicSpec(host: host), model: "claude-sonnet-5-5"))
        #expect(result.error as? ModelError == .blocked(.setupNotForeground))
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().map(\.background) == [true])
    }

    @Test func aFeatureRequestRefusedInTheBackgroundIsLoggedAsBackground() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, scene: SceneState(foreground: false)))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.backgroundNotAllowed))
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().map(\.background) == [true])
        #expect(await rig.ledger.openReservationCount == 0)
    }
}
