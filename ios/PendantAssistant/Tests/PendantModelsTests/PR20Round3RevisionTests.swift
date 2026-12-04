import Foundation
import Testing
@testable import PendantModels

// Round-3 review of PR 20 (2900b44), finding 2: the revision API the fix adds. These use the new API,
// so they do not compile on 2900b44; PR20Round3Tests.swift and PR20Round3TransportTests.swift hold the
// repros that do.

/// Finding 2: the policy revision the transport checks at its last step. Keeper's comes from
/// `AssistantLibrary.settingsRevision`.
@Suite struct SettingsRevisionTests {
    @Test func writesToPolicyFilesChangeTheRevisionAndLedgerWritesDoNot() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "pr20r3-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let other = AssistantLibrary(support: support)
        var last = library.settingsRevision
        func changed() -> Bool {
            defer { last = library.settingsRevision }
            return library.settingsRevision != last
        }
        try library.savePolicies([.ask: FeaturePolicy(allowCloud: true)])
        #expect(changed())
        // Another value for the same folder sees the same revision.
        #expect(other.settingsRevision == library.settingsRevision)
        try library.saveRoute([try #require(ModelRef("apple/system"))], for: .ask)
        #expect(changed())
        try library.saveDiscoveredModels([:])
        #expect(changed())
        // Recording a request must not invalidate its own decision.
        try library.save(Data("{}".utf8), name: UsageLedger.fileName)
        try library.save(Data("{}".utf8), name: ActivityLog.fileName)
        #expect(!changed())
        // Another folder has its own revision.
        let elsewhere = AssistantLibrary(support: support.appending(path: "other", directoryHint: .isDirectory))
        #expect(elsewhere.settingsRevision == 0)
    }
}

/// The gate's revision check.
@Suite struct GateRevisionTests {
    @Test func verdictsCarryTheRevisionReadBeforeTheSnapshot() async throws {
        let config = #"{"schema":1,"providers":[{"id":"stub","kind":"openai-chat-completions","name":"Stub","baseURL":"https://review.invalid/v1","auth":"bearer","models":[{"id":"m","context":4096}]}]}"#
        let spec = try #require(ModelCatalog.resolve(defaults: Data(config.utf8), user: nil).provider("stub"))
        let revision = RevisionCounter()
        // The switches change while the snapshot is read: the snapshot is stale at once.
        let gate = OutboundGate(policies: { revision.bump(); return [.ask: FeaturePolicy(allowCloud: true)] },
                                marks: FixedPrivacyMarks(privateIDs: []), revision: { revision.value })
        let verdicts = await gate.verdicts(provider: spec, url: try #require(spec.baseURL),
                                           purpose: .feature(.ask, background: false, sources: .ownerTextOnly))
        #expect(verdicts.revision == 0)
        #expect(!gate.isCurrent(verdicts))
        let setup = await gate.verdicts(provider: spec, url: try #require(spec.baseURL), purpose: .setup(background: false))
        #expect(setup.revision == 1)
        #expect(gate.isCurrent(setup))
    }
}

final class RevisionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0
    func bump() { lock.lock(); current += 1; lock.unlock() }
    var value: UInt64 { lock.lock(); defer { lock.unlock() }; return current }
}
