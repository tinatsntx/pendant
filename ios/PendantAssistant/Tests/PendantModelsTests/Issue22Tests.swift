import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

// Repros for issue 22, from the cross-family review of PR 20 at 51d5c7e, kept as regression tests.
// They use only API that d600a5f has, so each compiles there and fails, and passes with the fix.
// The tests that need the fix's API are in Issue22NewAPITests.swift.

private let discoveringStub = #"{"schema":1,"providers":[{"id":"stub","kind":"openai-chat-completions","name":"Stub","baseURL":"https://review.invalid/v1","auth":"none","discoverModels":true,"price":{"in":0,"out":0},"models":[{"id":"shipped","context":8192}]}]}"#

/// Item 1, the reviewer's catalog probe: a provider spec kept from before a discovery refresh still
/// got current verdicts from the gate, so a retry through it could use a model no longer listed.
@Suite struct StaleProviderSpecTests {
    @Test func aSpecReadBeforeADiscoveryRefreshIsRefusedAsPolicyChanged() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let defaults = Data(discoveringStub.utf8)
        try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
        try library.saveDiscoveredModels(["stub": [ModelEntry(id: "previous")]])
        let previous = try #require(try library.loadCatalog(defaults: defaults).provider("stub"))
        let gate = OutboundGate(policies: { library.loadPolicies() }, marks: EveryRecordingPrivate(), revision: { library.settingsRevision })
        let purpose = OutboundGate.Purpose.feature(.ask, background: false, sources: .ownerTextOnly)
        let url = try #require(previous.baseURL)

        let first = await gate.verdicts(provider: previous, url: url, purpose: purpose)
        #expect(first.foreground == nil)
        #expect(gate.isCurrent(first))

        // A refresh from AI settings replaces the live list.
        try library.saveDiscoveredModels(["stub": [ModelEntry(id: "replacement")]])
        #expect(!gate.isCurrent(first))

        // The retry's own snapshot, through the spec chosen before the refresh: refused, never current.
        let retry = await gate.verdicts(provider: previous, url: url, purpose: purpose)
        #expect(!gate.isCurrent(retry), "a spec read before the refresh must not get current verdicts")
        #expect(retry.foreground == .policyChanged)
        #expect(retry.background == .policyChanged)

        // A spec read after the refresh is current.
        let fresh = try #require(try library.loadCatalog(defaults: defaults).provider("stub"))
        let next = await gate.verdicts(provider: fresh, url: url, purpose: purpose)
        #expect(gate.isCurrent(next))
        #expect(next.foreground == nil)
    }

    /// The same for the owner's file and the switches: any write the gate depends on makes every
    /// provider read before it stale.
    @Test func anyPolicyFileWriteMakesEarlierSpecsStale() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let defaults = Data(tieredConfig.utf8)
        try library.savePolicies([.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)])
        let gate = OutboundGate(policies: { library.loadPolicies() }, marks: EveryRecordingPrivate(), revision: { library.settingsRevision })
        let purpose = OutboundGate.Purpose.feature(.ask, background: false, sources: .ownerTextOnly)
        for write in [{ try library.saveRoute([ref("mac/llama")], for: .ask, defaults: defaults) },
                      { try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)]) },
                      { try library.saveDiscoveredModels(["mac": [ModelEntry(id: "llama")]]) }] as [() throws -> Void] {
            let spec = try #require(try library.loadCatalog(defaults: defaults).provider("cloud"))
            let url = try #require(spec.baseURL)
            #expect(gate.isCurrent(await gate.verdicts(provider: spec, url: url, purpose: purpose)))
            try write()
            let after = await gate.verdicts(provider: spec, url: url, purpose: purpose)
            #expect(!gate.isCurrent(after))
            #expect(after.foreground == .policyChanged)
        }
    }
}

/// Item 2, the reviewer's routing probe: the cloud adapter refused with `policyChanged`, and the
/// router fell back and sent through the Mac on the old route.
@Suite struct PolicyChangedStopsTheRouteTests {
    @Test func policyChangedEndsTheRequestWithNoFallback() async throws {
        let calls = ScriptProbe()
        let state = RoutingState(policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)], savedCredentials: ["cloud"])
        let routed = router(try catalog(), state: state, scripts: ["cloud": [.fail(.blocked(.policyChanged))]], probe: calls)
        let result = await collect(routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)))
        #expect(calls.requests.map(\.model) == ["big"], "no other candidate may be sent to")
        #expect(result.error as? ModelError == .blocked(.policyChanged))
        #expect(result.events.isEmpty, "nothing is reported as a fallback or an answer")
    }

    /// Every pre-output error, and what the router must do with it: try the next, closer candidate,
    /// or end the request with that error. One row per `ModelError` case and per `OutboundRefusal`.
    static let table: [(error: ModelError, fallsBack: Bool)] = [
        (.offline, true),
        (.server(status: 503), true),
        (.rateLimited(retryAfter: 30), true),
        (.rateLimited(retryAfter: nil), true),
        (.invalidResponse, true),
        (.responseTooLarge, true),
        (.unavailable("Synthetic model not ready"), true),
        (.unsupportedLanguage("Synthetic language not supported"), true),
        (.notConfigured, true),
        (.unauthorized, true),
        (.overBudget, true),
        (.contextTooLong, true),
        (.blocked(.hostNotInConfig), true),
        (.blocked(.insecureScheme), true),
        (.blocked(.keyNotForHost), true),
        (.blocked(.priceUnknown), true),
        (.blocked(.ledgerNotSaved), true),
        (.blocked(.policyChanged), false),
        (.blocked(.featureNotAllowed), false),
        (.blocked(.backgroundNotAllowed), false),
        (.blocked(.setupNotForeground), false),
        (.blocked(.privateMaterial), false),
    ]

    @Test func everyRefusalHasARow() {
        let refusals = Set(Self.table.compactMap { row -> OutboundRefusal? in
            if case .blocked(let refusal) = row.error { return refusal }
            return nil
        })
        #expect(refusals == Set(OutboundRefusal.allCases))
    }

    @Test(arguments: Self.table.indices)
    func thePreOutputErrorTable(row: Int) async throws {
        let (error, fallsBack) = Self.table[row]
        let calls = ScriptProbe()
        let state = RoutingState(policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)], savedCredentials: ["cloud"])
        let routed = router(try catalog(), state: state, scripts: ["cloud": [.fail(error)]], probe: calls)
        let result = await collect(routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)))
        if fallsBack {
            #expect(calls.requests.map(\.model) == ["big", "llama"], "\(error)")
            #expect(result.error == nil, "\(error)")
            #expect(result.events.first == .fellBack(from: ref("cloud/big"), error: error), "\(error)")
            #expect(result.events.dropFirst().first == .answeredBy(ref("mac/llama"), .homeNetwork), "\(error)")
        } else {
            #expect(calls.requests.map(\.model) == ["big"], "\(error)")
            #expect(result.error as? ModelError == error, "\(error)")
            #expect(result.events.isEmpty, "\(error)")
        }
    }

    /// A refusal from the second candidate stops the route too: the on-device model is not tried.
    @Test func aStoppingRefusalAfterAFallbackStillStops() async throws {
        let calls = ScriptProbe()
        let state = RoutingState(policies: [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true)], savedCredentials: ["cloud"])
        let routed = router(try catalog(), state: state,
                            scripts: ["cloud": [.fail(.offline)], "mac": [.fail(.blocked(.policyChanged))]], probe: calls)
        let result = await collect(routed.stream(syntheticRequest, context: RoutingContext(feature: .ask)))
        #expect(calls.requests.map(\.model) == ["big", "llama"])
        #expect(result.error as? ModelError == .blocked(.policyChanged))
        #expect(result.events == [.fellBack(from: ref("cloud/big"), error: .offline)])
    }
}

// Review of PR #23: a catalog built without the owner's layer is for display only, and a model that
// only discovery listed disappears from the catalog when the list is replaced.
@Suite struct Issue22ReviewTests {
    private static let config = #"""
    { "schema": 1, "monthlyBudgetUSD": 10, "providers": [
      { "id": "openai", "kind": "openai-chat", "name": "OpenAI", "baseURL": "https://api.example.invalid/v1",
        "auth": "bearer", "discoverModels": true, "price": { "in": 1, "out": 2 }, "models": [] },
      { "id": "spare", "kind": "openai-chat", "name": "Spare", "baseURL": "https://spare.example.invalid/v1",
        "auth": "bearer", "price": { "in": 1, "out": 2 }, "models": [{ "id": "s1", "context": 1000, "maxOutput": 100 }] } ] }
    """#

    private func library() throws -> AssistantLibrary {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let library = AssistantLibrary(support: support)
        try FileManager.default.createDirectory(at: library.directory, withIntermediateDirectories: true)
        return library
    }

    @Test func anUnreadableOrRejectedOwnerLayerGivesADisplayOnlyCatalog() throws {
        let library = try library()
        defer { try? FileManager.default.removeItem(at: library.support) }
        // A repeated key: the owner's layer is rejected and the defaults stand in.
        try Data(#"{"schema":1,"routes":{"ask":["spare/s1"]},"routes":{}}"#.utf8).write(to: library.userConfigURL)
        let rejected = try library.loadCatalog(defaults: Data(Self.config.utf8))
        guard case .rejected = rejected.userLayer else { Issue.record("layer used"); return }
        #expect(rejected.provider("spare")?.catalogRevision == ModelCatalog.unusableRevision)
        #expect(rejected.provider("spare")?.catalogRevision != library.settingsRevision)
        // A directory where the file should be: it cannot be read.
        try FileManager.default.removeItem(at: library.userConfigURL)
        try FileManager.default.createDirectory(at: library.userConfigURL, withIntermediateDirectories: false)
        let unreadable = try library.loadCatalog(defaults: Data(Self.config.utf8))
        guard case .rejected = unreadable.userLayer else { Issue.record("layer used"); return }
        #expect(unreadable.provider("spare")?.catalogRevision == ModelCatalog.unusableRevision)
        // Once the file is readable again, the catalog is current.
        try FileManager.default.removeItem(at: library.userConfigURL)
        let readable = try library.loadCatalog(defaults: Data(Self.config.utf8))
        #expect(readable.provider("spare")?.catalogRevision == library.settingsRevision)
    }

    @Test func aDisplayOnlyCatalogNeverWidensAKeyOrOffersABudget() throws {
        let library = try library()
        defer { try? FileManager.default.removeItem(at: library.support) }
        let policies: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)]
        try library.saveRoute([ModelRef("spare/s1")!], for: .ask, defaults: Data(Self.config.utf8))
        let readable = try library.loadCatalog(defaults: Data(Self.config.utf8))
        #expect(!readable.isDisplayOnly)
        #expect(readable.providersUsedInBackground(policies: policies).contains("spare"))
        // The owner's file can no longer be read: the defaults stand in, display only.
        try FileManager.default.removeItem(at: library.userConfigURL)
        try FileManager.default.createDirectory(at: library.userConfigURL, withIntermediateDirectories: false)
        let fallback = try library.loadCatalog(defaults: Data(Self.config.utf8))
        #expect(fallback.isDisplayOnly)
        #expect(fallback.providersUsedInBackground(policies: policies).isEmpty)
        #expect(fallback.keyAccessibility(for: "spare", policies: policies) == .whenUnlockedThisDeviceOnly)
    }

    @Test func theRouterChoosesNoOffPhoneModelFromADisplayOnlyCatalog() throws {
        let library = try library()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try library.saveRoute([ModelRef("spare/s1")!], for: .ask, defaults: Data(Self.config.utf8))
        let policy = FeaturePolicy(allowCloud: true, allowOffDeviceInBackground: true)
        var ceiling = Locality.cloud
        let readable = try library.loadCatalog(defaults: Data(Self.config.utf8))
        if case .skipped(let reason) = ModelRouter.eligibility(of: ModelRef("spare/s1")!, provider: readable.provider("spare"),
            hasAdapter: true, policy: policy, background: false, budget: { _ in 10 }, now: nil, ceiling: &ceiling) {
            Issue.record("readable catalog skipped: \(reason)")
        }
        try FileManager.default.removeItem(at: library.userConfigURL)
        try FileManager.default.createDirectory(at: library.userConfigURL, withIntermediateDirectories: false)
        let fallback = try library.loadCatalog(defaults: Data(Self.config.utf8))
        ceiling = .cloud
        let verdict = ModelRouter.eligibility(of: ModelRef("spare/s1")!, provider: fallback.provider("spare"),
            hasAdapter: true, policy: policy, background: false, budget: { _ in 10 }, now: nil, ceiling: &ceiling)
        guard case .skipped(.settingsUnreadable) = verdict else { Issue.record("display-only catalog offered \(verdict)"); return }
    }

    @Test func aDiscoveryOnlyModelDisappearsWhenTheListIsReplaced() throws {
        let library = try library()
        defer { try? FileManager.default.removeItem(at: library.support) }
        try library.saveDiscoveredModels(["openai": [ModelEntry(id: "found-1")]])
        let before = try library.loadCatalog(defaults: Data(Self.config.utf8))
        #expect(before.model(ModelRef("openai/found-1")!) != nil)
        try library.saveDiscoveredModels(["openai": [ModelEntry(id: "found-2")]])
        let after = try library.loadCatalog(defaults: Data(Self.config.utf8))
        #expect(after.model(ModelRef("openai/found-1")!) == nil)
        #expect(after.model(ModelRef("openai/found-2")!) != nil)
        #expect(before.provider("openai")?.catalogRevision != library.settingsRevision, "the earlier spec is stale")
    }
}
