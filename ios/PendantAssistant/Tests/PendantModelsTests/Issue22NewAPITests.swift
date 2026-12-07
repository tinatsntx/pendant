import Foundation
import Testing
@testable import PendantModels
import PendantModelsTesting

// Issue 22 tests that use the fix's API (`ProviderSpec.catalogRevision`, `ModelCatalog.revision`,
// `ModelRouter.fallback(after:)`), so they do not compile on d600a5f. The repros are in Issue22Tests.swift.

private let discoveringStub = #"{"schema":1,"providers":[{"id":"stub","kind":"openai-chat-completions","name":"Stub","baseURL":"https://review.invalid/v1","auth":"none","discoverModels":true,"price":{"in":0,"out":0},"models":[{"id":"shipped","context":8192}]}]}"#

private func temporaryLibrary() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    return (AssistantLibrary(support: support), support)
}

@Suite struct CatalogRevisionBindingTests {
    /// The library binds the catalog and every provider to the revision read before its files, and
    /// a discovery refresh that removes a model makes the earlier binding stale.
    @Test func loadCatalogBindsEveryProviderAndARefreshMovesTheRevision() throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let defaults = Data(discoveringStub.utf8)
        try library.saveDiscoveredModels(["stub": [ModelEntry(id: "previous")]])
        let before = try library.loadCatalog(defaults: defaults)
        #expect(before.revision == library.settingsRevision)
        #expect(before.providers.allSatisfy { $0.catalogRevision == library.settingsRevision })
        #expect(before.provider("stub")?.model("previous") != nil)

        try library.saveDiscoveredModels(["stub": [ModelEntry(id: "replacement")]])
        let after = try library.loadCatalog(defaults: defaults)
        #expect(after.provider("stub")?.model("previous") == nil, "the refresh removed the model")
        #expect(after.provider("stub")?.model("replacement") != nil)
        let stale = try #require(before.revision)
        #expect(try #require(after.revision) > stale)
        #expect(library.settingsRevision != stale)
    }

    /// A provider bound to a revision the gate has moved past is refused before anything else is
    /// checked, even one the gate would otherwise allow, and for setup as well as features.
    @Test func theGateRefusesAStaleBindingForEveryPurpose() async throws {
        let revision = Revision(5)
        let gate = OutboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] }, marks: FixedPrivacyMarks(privateIDs: []),
                                revision: { revision.value })
        var spec = try #require(try catalog().provider("cloud"))
        let url = try #require(spec.baseURL)
        for purpose in [OutboundGate.Purpose.feature(.ask, background: false, sources: .ownerTextOnly), .setup(background: false)] {
            spec.catalogRevision = 5
            let current = await gate.verdicts(provider: spec, url: url, purpose: purpose)
            #expect(current.foreground == nil)
            #expect(current.revision == 5)
            #expect(gate.isCurrent(current))

            spec.catalogRevision = 4
            let stale = await gate.verdicts(provider: spec, url: url, purpose: purpose)
            #expect(stale == OutboundGate.Verdicts(foreground: .policyChanged, background: .policyChanged, revision: 4))
            #expect(!gate.isCurrent(stale))
        }
    }

    /// A spec not read from Assistant Library is checked only against the gate's own snapshot, as before.
    @Test func anUnboundSpecUsesTheGatesRevision() async throws {
        let revision = Revision(7)
        let gate = OutboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] }, marks: FixedPrivacyMarks(privateIDs: []),
                                revision: { revision.value })
        let spec = try #require(try catalog().provider("cloud"))
        #expect(spec.catalogRevision == nil)
        let verdicts = await gate.verdicts(provider: spec, url: try #require(spec.baseURL),
                                           purpose: .feature(.ask, background: false, sources: .ownerTextOnly))
        #expect(verdicts.revision == 7)
        #expect(verdicts.foreground == nil)
        revision.value = 8
        #expect(!gate.isCurrent(verdicts))
    }

    /// The registry's entries and adapters carry the binding, so the router's candidates do too.
    @Test func theRegistryKeepsTheBinding() throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
        let seen = SeenRevisions()
        let scripted = scriptedFactories()
        let factories = scripted.mapValues { make -> ProviderFactory in { spec in seen.add(spec.catalogRevision); return make(spec) } }
        let registry = ModelRegistry(catalog: try library.loadCatalog(defaults: Data(tieredConfig.utf8)), factories: factories)
        #expect(registry.entries.allSatisfy { $0.spec.catalogRevision == library.settingsRevision })
        // Each adapter was made from the bound spec.
        #expect(seen.values.count == registry.entries.count)
        #expect(seen.values.allSatisfy { $0 == library.settingsRevision })
    }
}

/// The documented fallback rule agrees with the table the router is tested against.
@Suite struct FallbackRuleTests {
    @Test func theRuleMatchesTheTable() {
        for (error, fallsBack) in PolicyChangedStopsTheRouteTests.table {
            #expect(ModelRouter.fallback(after: error) == (fallsBack ? .nextCandidate : .stop), "\(error)")
        }
    }
}

private final class Revision: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: UInt64
    init(_ value: UInt64) { _value = value }
    var value: UInt64 {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

private final class SeenRevisions: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [UInt64?] = []
    func add(_ value: UInt64?) { lock.lock(); _values.append(value); lock.unlock() }
    var values: [UInt64?] { lock.lock(); defer { lock.unlock() }; return _values }
}
