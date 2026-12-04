import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

// Repros for the round-3 review of PR 20 (2900b44), kept as regression tests. Each fails on 2900b44
// and passes with the fix. `StaleSnapshotTests` needs the gate's revision, which 2900b44 lacks.

private let foregroundOnly: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true)]

/// Switches the test can change while a request runs, with a revision that changes with them, and a
/// count of how many times the gate read them.
private final class Switches: @unchecked Sendable {
    private let lock = NSLock()
    private var policies: [Feature: FeaturePolicy]
    private var revision: UInt64 = 0
    private var reads = 0

    init(_ policies: [Feature: FeaturePolicy]) { self.policies = policies }

    func read() -> [Feature: FeaturePolicy] {
        lock.lock()
        defer { lock.unlock() }
        reads += 1
        return policies
    }

    func change(to policies: [Feature: FeaturePolicy]) {
        lock.lock()
        self.policies = policies
        revision += 1
        lock.unlock()
    }

    var current: UInt64 { lock.lock(); defer { lock.unlock() }; return revision }
    var readCount: Int { lock.lock(); defer { lock.unlock() }; return reads }
}

/// The gate over `switches`, its revision included, as Keeper builds it over Assistant Library.
private func gate(_ switches: Switches) -> OutboundGate {
    OutboundGate(policies: { switches.read() }, marks: FixedPrivacyMarks(privateIDs: []), revision: { switches.current })
}

/// An environment over `rig` with the given gate and scene state. The session's protocol list is read
/// while the session and its task are created, after the gate's snapshot and before the final
/// decision, so `onSessionCreated` runs exactly in that window.
private func environment(_ rig: Rig, gate: OutboundGate? = nil, scene: SceneState = SceneState(),
                         onSessionCreated: @escaping @Sendable () -> Void = {}) -> TransportEnvironment {
    let base = rig.environment
    return TransportEnvironment(
        credentials: base.credentials, ledger: base.ledger, activity: base.activity, gate: gate ?? base.gate,
        session: SessionOptions(idleTimeout: 10, totalTimeout: 30, protocolClasses: {
            onSessionCreated()
            return [StubURLProtocol.self]
        }),
        budget: base.budget, sleep: base.sleep, now: base.now, maximumRetryDelay: base.maximumRetryDelay,
        inForeground: { scene.foreground })
}

/// Finding 2: 2900b44 read and decoded the switches four times for a foreground feature's first
/// attempt (twice up front, twice in `open`). Now each attempt reads them once.
@Suite struct OneReadPerAttemptTests {
    @Test func aForegroundFirstAttemptReadsTheSwitchesOnce() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let switches = Switches(foregroundOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, gate: OutboundGate(policies: { switches.read() },
                                                                                             marks: FixedPrivacyMarks(privateIDs: []))))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(rig.server.requests.count == 1)
        #expect(switches.readCount == 1)
    }

    @Test func aRetryTakesOneFreshSnapshot() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let switches = Switches(foregroundOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, gate: OutboundGate(policies: { switches.read() },
                                                                                             marks: FixedPrivacyMarks(privateIDs: []))))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(rig.server.requests.count == 2)
        #expect(switches.readCount == 2)
    }
}

/// Finding 2: cloud use is withdrawn after the attempt's snapshot and before the task is resumed.
/// The final decision sees the snapshot is stale, refuses, cancels the unstarted task and does not
/// retry. 2900b44 sent the request on the withdrawn permission.
@Suite struct StaleSnapshotTests {
    @Test func aPermissionWithdrawnBeforeResumeIsNotUsed() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse")), .sse(try fixture("anthropic-text.sse"))],
                      policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let switches = Switches(foregroundOnly)
        let env = environment(rig, gate: gate(switches), onSessionCreated: { switches.change(to: [.ask: .onDeviceOnly]) })
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages, environment: env)
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.policyChanged))
        #expect(rig.server.requests.isEmpty)
        #expect(StubURLProtocol.strayRequests(to: host) == 0)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.outcome) == [.blocked(.policyChanged)])
        #expect(entries.map(\.attempt) == [1])
        #expect(rig.sleeps.values.isEmpty)
        #expect(await rig.ledger.openReservationCount == 0)
    }

    /// The same window for "Test key": a settings change before resume refuses it too.
    @Test func setupIsRefusedWhenSettingsChangeBeforeResume() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(200, #"{"data":[]}"#)], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let switches = Switches([:])
        let setup = ProviderSetup(environment: environment(rig, gate: gate(switches), onSessionCreated: { switches.change(to: [:]) }))
        await #expect(throws: ModelError.blocked(.policyChanged)) {
            _ = try await setup.testKey(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().map(\.outcome) == [.blocked(.policyChanged)])
    }

    /// No change: the snapshot is current and the request is sent.
    @Test func anUnchangedSnapshotSends() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.sse(try fixture("anthropic-text.sse"))], policies: foregroundOnly)
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let switches = Switches(foregroundOnly)
        let provider = NetworkModelProvider(spec: try anthropicSpec(host: host), wire: .anthropicMessages,
                                            environment: environment(rig, gate: gate(switches)))
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(rig.server.requests.count == 1)
    }
}

/// Finding 3: with the app already in the background, setup is refused as `setupNotForeground`, and
/// logged so, before the key is read. 2900b44 read the key first and reported its absence.
@Suite struct SceneRefusalBeforeKeyTests {
    @Test func backgroundSetupWithNoKeyIsRefusedForTheScene() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(200, #"{"data":[]}"#)], policies: [:])
        let setup = ProviderSetup(environment: environment(rig, scene: SceneState(foreground: false)))
        await #expect(throws: ModelError.blocked(.setupNotForeground)) {
            _ = try await setup.listModels(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
        let entries = await rig.activity.entries()
        #expect(entries.map(\.outcome) == [.blocked(.setupNotForeground)])
        #expect(entries.map(\.background) == [true])
    }

    @Test func backgroundSetupWithAKeyForAnotherOriginIsRefusedForTheScene() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(200, #"{"data":[]}"#)], policies: [:])
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host, port: 8443),
                                 accessibility: .whenUnlockedThisDeviceOnly)
        let setup = ProviderSetup(environment: environment(rig, scene: SceneState(foreground: false)))
        await #expect(throws: ModelError.blocked(.setupNotForeground)) {
            _ = try await setup.testKey(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
        #expect(await rig.activity.entries().map(\.outcome) == [.blocked(.setupNotForeground)])
    }

    /// In the foreground the missing key is still reported as before.
    @Test func foregroundSetupWithNoKeyIsNotConfigured() async throws {
        let host = uniqueHost()
        let rig = Rig(host: host, replies: [.json(200, #"{"data":[]}"#)], policies: [:])
        let setup = ProviderSetup(environment: environment(rig))
        await #expect(throws: ModelError.notConfigured) {
            _ = try await setup.listModels(try anthropicSpec(host: host))
        }
        #expect(rig.server.requests.isEmpty)
    }
}
