import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PendantModels
@testable import PendantModelsTransport

// Issue 22, item 1, end to end: a retry read the latest settings revision but sent through the
// provider spec captured before the first attempt, so a model list changed in between was ignored.
// Uses only API that d600a5f has: the first test fails there (the retry is sent) and passes with the fix.

private func discoveringConfig(host: String) -> String {
    """
    { "schema": 1, "monthlyBudgetUSD": 10, "providers": [
      { "id": "anthropic", "kind": "anthropic-messages", "name": "Claude", "baseURL": "https://\(host)",
        "auth": "x-api-key", "headers": { "anthropic-version": "2023-06-01" }, "discoverModels": true,
        "price": { "in": 2, "out": 10 },
        "models": [{ "id": "claude-sonnet-5-5", "context": 1000000, "maxOutput": 8192 }] } ] }
    """
}

/// A library in a temporary folder whose switches allow cloud use for Ask, the provider read from
/// it, and an environment whose gate reads the library's switches and revision, as Keeper builds it.
private struct LibraryRig {
    let rig: Rig
    let library: AssistantLibrary
    let support: URL
    let spec: ProviderSpec

    init(replies: [StubReply]) throws {
        let host = uniqueHost()
        rig = Rig(host: host, replies: replies)
        support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        library = AssistantLibrary(support: support)
        try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
        try library.saveDiscoveredModels(["anthropic": [ModelEntry(id: "claude-sonnet-5-5")]])
        spec = try #require(try library.loadCatalog(defaults: Data(discoveringConfig(host: host).utf8)).provider("anthropic"))
        try rig.credentials.save(try #require(APIKey(syntheticKey)), provider: "anthropic", origin: try origin(host),
                                 accessibility: .whenUnlockedThisDeviceOnly)
    }

    func provider(duringBackoff: @escaping @Sendable () throws -> Void) -> NetworkModelProvider {
        let base = rig.environment
        let library = library
        let gate = OutboundGate(policies: { library.loadPolicies() }, marks: FixedPrivacyMarks(privateIDs: []),
                                revision: { library.settingsRevision })
        let environment = TransportEnvironment(
            credentials: base.credentials, ledger: base.ledger, activity: base.activity, gate: gate, session: base.session,
            budget: base.budget, sleep: { _ in try duringBackoff() }, now: base.now, maximumRetryDelay: base.maximumRetryDelay)
        return NetworkModelProvider(spec: spec, wire: .anthropicMessages, environment: environment)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: support) }
}

@Suite struct RetryBoundToCatalogRevisionTests {
    /// The reviewer's case: the live model list is refreshed while the first attempt's 503 backs off.
    /// The retry is refused with `policyChanged` and nothing more reaches the server.
    @Test func aRetryAfterTheModelListChangedIsRefused() async throws {
        let setup = try LibraryRig(replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))])
        defer { setup.cleanUp() }
        let library = setup.library
        let provider = setup.provider {
            try library.saveDiscoveredModels(["anthropic": [ModelEntry(id: "claude-replacement")]])
        }
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.policyChanged))
        #expect(setup.rig.server.requests.count == 1, "the retry must not be sent through the stale provider")
        let outcomes = await setup.rig.activity.entries().map(\.outcome)
        #expect(outcomes.last == .blocked(.policyChanged))
        #expect(await setup.rig.ledger.monthlySpend()["anthropic", default: 0] == 0, "the reservation is released")
    }

    /// A switch change during the wait does the same.
    @Test func aRetryAfterASwitchChangeIsRefused() async throws {
        let setup = try LibraryRig(replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))])
        defer { setup.cleanUp() }
        let library = setup.library
        let provider = setup.provider {
            try library.savePolicies([.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)])
        }
        let result = await drain(provider.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.policyChanged))
        #expect(setup.rig.server.requests.count == 1)
    }

    /// With nothing changed, the bound provider retries as before.
    @Test func aRetryWithNothingChangedIsSent() async throws {
        let setup = try LibraryRig(replies: [.json(503, "{}"), .sse(try fixture("anthropic-text.sse"))])
        defer { setup.cleanUp() }
        let provider = setup.provider {}
        let result = await drain(provider.send(askRequest()))
        #expect(result.error == nil)
        #expect(setup.rig.server.requests.count == 2)
    }

    /// A provider read before a change is refused on its first attempt too, before anything is reserved.
    @Test func aFirstAttemptThroughAStaleProviderIsRefused() async throws {
        let setup = try LibraryRig(replies: [.sse(try fixture("anthropic-text.sse"))])
        defer { setup.cleanUp() }
        try setup.library.saveDiscoveredModels(["anthropic": [ModelEntry(id: "claude-replacement")]])
        let result = await drain(setup.provider {}.send(askRequest()))
        #expect(result.error as? ModelError == .blocked(.policyChanged))
        #expect(setup.rig.server.requests.isEmpty)
        #expect(await setup.rig.ledger.monthlySpend()["anthropic", default: 0] == 0)
    }
}
