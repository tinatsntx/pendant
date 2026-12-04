import Foundation
import PendantModels
import Testing

/// Phase 2b: Private marks stored in Assistant Library and the shared source check (§4.3).
@Suite struct PrivateMarksTests {
    private func library() -> (AssistantLibrary, URL) {
        let support = FileManager.default.temporaryDirectory.appending(path: "marks-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (AssistantLibrary(support: support), support)
    }

    @Test func marksPersistAcrossInstances() throws {
        let (first, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        #expect(try first.loadPrivateMarks() == PrivateMarkSet())
        try first.setPrivate(true, day: "2026-12-01")
        try first.setPrivate(true, recording: "rec-A")
        let second = AssistantLibrary(support: support)
        #expect(try second.loadPrivateMarks() == PrivateMarkSet(days: ["2026-12-01"], recordings: ["rec-A"]))
        try second.setPrivate(false, day: "2026-12-01")
        #expect(try first.loadPrivateMarks() == PrivateMarkSet(recordings: ["rec-A"]))
    }

    @Test func aMarkChangeBumpsTheSettingsRevision() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let start = library.settingsRevision
        try library.setPrivate(true, recording: "rec-A")
        let marked = library.settingsRevision
        #expect(marked > start)
        // Setting a mark that is already set changes nothing and leaves the revision.
        try library.setPrivate(true, recording: "rec-A")
        #expect(library.settingsRevision == marked)
        try library.setPrivate(true, day: "2026-12-02")
        #expect(library.settingsRevision > marked)
    }

    /// The outbound gate documents that its revision covers the marks: a decision taken before a mark
    /// change is no longer current after it.
    @Test func aMarkChangeInvalidatesAGateDecision() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let gate = OutboundGate(policies: { [.ask: FeaturePolicy(allowCloud: true)] },
                                marks: StoredPrivacyMarks(library: library, recordingDays: FixedRecordingDays([:])),
                                revision: { library.settingsRevision })
        let spec = try #require(try ModelCatalog.resolve(defaults: Data(Self.config.utf8), user: nil).provider("cloud"))
        let url = try #require(URL(string: Self.endpoint + "/v1/messages"))
        let verdicts = await gate.verdicts(provider: spec, url: url,
                                           purpose: .feature(.ask, background: false, sources: .recordings(["rec-A"])))
        #expect(verdicts.foreground == nil)
        #expect(gate.isCurrent(verdicts))
        try library.setPrivate(true, recording: "rec-A")
        #expect(!gate.isCurrent(verdicts))
        let after = await gate.verdicts(provider: spec, url: url,
                                        purpose: .feature(.ask, background: false, sources: .recordings(["rec-A"])))
        #expect(after.foreground == .privateMaterial)
    }

    @Test func aRecordingIsPrivateThroughItsDay() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, day: "2026-12-01")
        let days = FixedRecordingDays(["a": ["2026-12-01"], "b": ["2026-12-02"], "c": ["2026-11-30", "2026-12-01"]])
        let marks = StoredPrivacyMarks(library: library, recordingDays: days)
        // "unplaced" has no known day while a day is marked, so it counts as Private.
        #expect(await marks.privateRecordings(among: ["a", "b", "c", "unplaced"]) == ["a", "c", "unplaced"])
        try library.setPrivate(false, day: "2026-12-01")
        // With no day marked, a recording's day does not matter.
        #expect(await marks.privateRecordings(among: ["a", "b", "c", "unplaced"]).isEmpty)
    }

    @Test func anUnreadableMarksFileMakesEverythingPrivateAndIsKept() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, recording: "x")
        let file = library.directory.appending(path: "private-marks.json")
        for bad in [#"{"schema": 1, "days": [], "days": [], "recordings": []}"#, #"{"schema": 2, "days": [], "recordings": []}"#, "not json"] {
            try Data(bad.utf8).write(to: file)
            #expect(throws: (any Error).self) { try library.loadPrivateMarks() }
            let marks = StoredPrivacyMarks(library: library, recordingDays: FixedRecordingDays([:]))
            #expect(await marks.privateRecordings(among: ["a", "b"]) == ["a", "b"])
            // Never rewritten until fixed or removed.
            #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "y") }
            #expect(try Data(contentsOf: file) == Data(bad.utf8))
        }
    }

    @Test func onlyRealDaysAndIDsCanBeMarked() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        for day in ["2026-1-01", "../x", "", "2026-12-01\n", "２０２６-12-01"] {
            #expect(throws: (any Error).self) { try library.setPrivate(true, day: day) }
        }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "") }
        #expect(throws: (any Error).self) { try library.setPrivate(true, recording: "a\nb") }
    }

    // MARK: The shared source check

    @Test func theSourceCheckLeavesOutPrivateAndUnknownSources() async {
        let items = [
            SourcedItem(sources: ["a"], value: 1),
            SourcedItem(sources: ["b"], value: 2),
            SourcedItem(sources: [], value: 3),          // unknown source: Private
            SourcedItem(sources: ["a", "c"], value: 4),  // derived from a Private recording
            SourcedItem(sources: ["c"], value: 5),
        ]
        let result = await SourceCheck.filter(items, marks: FixedPrivacyMarks(privateIDs: ["b"]))
        #expect(result.allowed.map(\.value) == [1, 4, 5])
        #expect(result.leftOut == 2)
        #expect(result.privateRecordings == ["b"])
        #expect(result.allowedSources == ["a", "c"])
    }

    @Test func theSourceCheckReadsTheMarksAsTheyStandNow() async throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = StoredPrivacyMarks(library: library, recordingDays: FixedRecordingDays([:]))
        let items = [SourcedItem(sources: ["a"], value: "x")]
        #expect(await SourceCheck.filter(items, marks: marks).allowed.count == 1)
        try library.setPrivate(true, recording: "a")
        #expect(await SourceCheck.filter(items, marks: marks).allowed.isEmpty)
    }

    @Test func theGateViewOfItems() {
        #expect(SourceCheck.textSources(of: [SourcedItem<Int>]()) == .ownerTextOnly)
        #expect(SourceCheck.textSources(of: [SourcedItem(sources: ["a"], value: 1), SourcedItem(sources: ["b"], value: 2)]) == .recordings(["a", "b"]))
        #expect(SourceCheck.textSources(of: [SourcedItem(sources: ["a"], value: 1), SourcedItem(sources: [], value: 2)]) == .unknown)
    }

    // MARK: AI notes

    @Test func aiNotesPersistAndSearch() throws {
        let (library, support) = library()
        defer { try? FileManager.default.removeItem(at: support) }
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let (note, truncated) = try AINoteRules.make(text: "  You promised Maria the repair list.  ", title: "Promises\nyesterday",
                                                    source: "ChatGPT", day: "2026-12-01", now: now)
        #expect(!truncated)
        #expect(note.title == "Promises yesterday")
        #expect(note.text == "You promised Maria the repair list.")
        #expect(note.sourceLabel == "AI note · from ChatGPT")
        try library.addAINote(note)
        let other = try AINoteRules.make(text: "Café plans", title: nil, source: nil, day: "2026-12-02", now: now).note
        try library.addAINote(other)
        let reread = try AssistantLibrary(support: support).loadAINotes()
        #expect(reread.map(\.id) == [note.id, other.id])
        #expect(reread[1].source == AINoteRules.defaultSource)
        #expect(AINoteRules.days(matching: "maria REPAIR", in: reread) == ["2026-12-01"])
        #expect(AINoteRules.days(matching: "cafe", in: reread) == ["2026-12-02"])
        #expect(AINoteRules.days(matching: "", in: reread).isEmpty)
        try library.deleteAINote(id: note.id)
        #expect(try library.loadAINotes().map(\.id) == [other.id])
        // AI notes are not a policy file: saving one never invalidates a gate decision.
        let revision = library.settingsRevision
        try library.addAINote(note)
        #expect(library.settingsRevision == revision)
    }

    @Test func aiNoteRulesCapAndRefuse() throws {
        let now = Date()
        let long = String(repeating: "a", count: AINoteRules.maximumTextCharacters + 5)
        let made = try AINoteRules.make(text: long, title: nil, source: nil, day: "2026-12-01", now: now)
        #expect(made.truncated)
        #expect(made.note.text.hasPrefix(String(repeating: "a", count: AINoteRules.maximumTextCharacters)))
        #expect(made.note.text.contains("Keeper kept the first"))
        #expect(throws: (any Error).self) { try AINoteRules.make(text: "  \n ", title: nil, source: nil, day: "2026-12-01", now: now) }
        #expect(throws: (any Error).self) { try AINoteRules.make(text: "x", title: nil, source: nil, day: "bad", now: now) }
    }

    static let endpoint = "https://api.example.invalid"
    static let config = """
        { "schema": 1, "monthlyBudgetUSD": 10,
          "providers": [
            { "id": "cloud", "kind": "anthropic-messages", "name": "Cloud", "baseURL": "\(endpoint)", "auth": "x-api-key",
              "models": [{ "id": "big", "context": 100000, "price": { "in": 1, "out": 1 } }] } ],
          "routes": {} }
        """
}
