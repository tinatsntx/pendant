#if canImport(SQLite3)
import Foundation
import PendantAssistant
@testable import PendantAssistantStore
import PendantModels
import Testing

// Phase 4b-1: recap schedules and their history in `assistant.sqlite3`, schema version 3. Synthetic data only.

enum RecapSeed {
    static let recording1 = "dev:1:e1:10:0"
    static let recording2 = "dev:1:e1:20:0"

    static func source(_ recording: String, ordinal: Int, quote: String) -> TodoSource {
        TodoSource(recordingID: recording, ordinal: ordinal, startOffset: Double(ordinal * 10), endOffset: Double(ordinal * 10 + 9),
                   date: storeDate(Double(ordinal)), quote: quote, passageHash: "hash-\(ordinal)", recordingRevision: nil,
                   sourceVersion: "v1")
    }

    static let recap = RecapSchedule(id: "recap", kind: .recap, title: RecapWording.recapTitle, hour: 7, minute: 0,
                                     created: storeDate(10), updated: storeDate(10), start: storeDate(10))
    static let prompt = RecapSchedule(id: "prompt-1", kind: .prompt, title: "Kite check", prompt: "What did we say about the kite?",
                                      hour: 20, minute: 30, weekdays: [2, 4, 6], coverage: .sameDay, created: storeDate(20),
                                      updated: storeDate(20), start: storeDate(20))
    static let newPrompt = RecapSchedule(id: "prompt-2", kind: .prompt, title: "Lantern", prompt: "Any news on the lantern budget?",
                                         hour: 18, minute: 0, created: storeDate(600), updated: storeDate(600), start: storeDate(600))
    static var recapRetimed: RecapSchedule {
        var changed = recap
        changed.hour = 6
        changed.minute = 45
        changed.updated = storeDate(600)
        changed.start = storeDate(600)
        return changed
    }

    static let recapBody = RecapBody(items: [
        RecapItem(section: .summary, text: "Talked about: kite, lantern", sources: [source(recording1, ordinal: 1, quote: "the blue kite")]),
        RecapItem(section: .todos, text: "Buy kite string", sources: [source(recording1, ordinal: 2, quote: "buy kite string")]),
        RecapItem(section: .highlights, text: "The lantern budget was agreed",
                  sources: [source(recording2, ordinal: 3, quote: "agreed the lantern budget")]),
    ])
    static let recapEntry = RecapEntry(id: "entry-recap", scheduleID: "recap", occurrence: "2026-12-02", kind: .recap,
                                       title: RecapWording.recapTitle, prompt: "", coveredDay: "2026-12-01", due: storeDate(100),
                                       created: storeDate(101), updated: storeDate(101), trigger: .wake, state: .ready,
                                       writer: "apple/system#recap-1", modelID: "apple/system", fingerprint: "fp-1", notifyPending: true,
                                       body: recapBody)
    static let answered = RecapEntry(id: "entry-prompt", scheduleID: "prompt-1", occurrence: "2026-12-02", kind: .prompt,
                                     title: "Kite check", prompt: "What did we say about the kite?", coveredDay: "2026-12-02",
                                     due: storeDate(200), created: storeDate(201), updated: storeDate(201), trigger: .open, state: .ready,
                                     writer: "apple/system#prompt-1", modelID: "apple/system", fingerprint: "fp-2",
                                     body: RecapBody(answer: "It is blue [1].",
                                                     citations: [RecapCitation(number: 1, source: source(recording1, ordinal: 1, quote: "the blue kite"))],
                                                     answerSources: [recording1]))
    static var nextRecap: RecapEntry {
        var entry = recapEntry
        entry.id = "entry-recap-2"
        entry.occurrence = "2026-12-03"
        entry.coveredDay = "2026-12-02"
        entry.due = storeDate(700)
        entry.created = storeDate(701)
        entry.updated = storeDate(701)
        return entry
    }
    /// The 2026-12-02 recap again, written after a late transcript, by a catch-up when Keeper opened.
    static var recapAgain: RecapEntry {
        var entry = recapEntry
        entry.id = "entry-recap-late"
        entry.created = storeDate(800)
        entry.updated = storeDate(800)
        entry.trigger = .open
        entry.notifyPending = false
        entry.fingerprint = "fp-late"
        entry.body.items.append(RecapItem(section: .followUps, text: "Check in with Rowan",
                                          sources: [source(recording2, ordinal: 4, quote: "check in with Rowan")]))
        return entry
    }

    static func fill(_ store: AssistantStore) async throws {
        try await store.saveRecapSchedule(recap)
        try await store.saveRecapSchedule(prompt)
        try await store.storeRecapEntry(recapEntry, stillCurrent: { true })
        try await store.storeRecapEntry(answered, stillCurrent: { true })
    }

    /// Turns a store into the genuine version 2 file phase 4a wrote: version 2's tables, none of version 3's, and
    /// `user_version` 2.
    static func makeVersionTwo(_ store: AssistantStore) async throws {
        for table in ["recap_schedules", "recap_entries", "recap_entry_sources", "recap_deleted_runs"] {
            try await store.executeForTests("DROP TABLE \(table)")
        }
        try await store.executeForTests("PRAGMA user_version = 2")
    }
}

func recapStore(_ support: URL) async throws -> AssistantStore {
    let store = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(store)
    try await TodoSeed.fill(store)
    try await RecapSeed.fill(store)
    return store
}

@Test func aVersionTwoFileIsUpgradedKeepingItsHistoryAndToDos() async throws {
    let support = try storeTemporaryDirectory()
    let old = AssistantStore(support: support, now: { storeDate(0) })
    try await StoreSeed.fill(old)
    try await TodoSeed.fill(old)
    let history = try await snapshot(of: old)
    try await RecapSeed.makeVersionTwo(old)
    await old.close()
    #expect(try tableNames(support) == AssistantStore.requiredTables[2])

    let store = AssistantStore(support: support, now: { storeDate(1) })
    let upgraded = try await snapshot(of: store)
    #expect(upgraded == history)
    #expect(upgraded.schedules.isEmpty && upgraded.entries.isEmpty)
    #expect(try tableNames(support) == AssistantStore.requiredTables[3])
    let db = try StoreDatabase(url: storeFile(support), create: false)
    var version: Int64 = -1
    try db.query("PRAGMA user_version") { version = $0.integer(0) }
    #expect(version == 3)
    #expect(try FileManager.default.contentsOfDirectory(atPath: storeLibrary(support).path).allSatisfy { $0.hasPrefix("assistant.sqlite3") })
}

@Test func schedulesAndHistoryReadTheSameAfterAReopen() async throws {
    let support = try storeTemporaryDirectory()
    let store = try await recapStore(support)
    #expect(try await store.recapSchedules() == [RecapSeed.recap, RecapSeed.prompt])
    // Newest run first.
    #expect(try await store.recapEntries() == [RecapSeed.answered, RecapSeed.recapEntry])
    #expect(try await store.recapEntry("entry-recap") == RecapSeed.recapEntry)
    #expect(try await store.recapEntryRecordings() == [RecapSeed.recording1, RecapSeed.recording2])
    let before = try await snapshot(of: store)
    await store.close()
    let reopened = AssistantStore(support: support)
    #expect(try await snapshot(of: reopened) == before)
    #expect(try await reopened.recapSchedules().first { $0.id == "prompt-1" }?.weekdays == [2, 4, 6])
}

@Test func aScheduleIsReplacedAndDeletedWithoutTouchingItsHistory() async throws {
    let store = try await recapStore(storeTemporaryDirectory())
    try await store.saveRecapSchedule(RecapSeed.recapRetimed)
    #expect(try await store.recapSchedules().first { $0.id == "recap" } == RecapSeed.recapRetimed)
    try await store.deleteRecapSchedule("prompt-1")
    #expect(try await store.recapSchedules().map(\.id) == ["recap"])
    // History reads the same after its schedule goes.
    #expect(try await store.recapEntry("entry-prompt") == RecapSeed.answered)
}

/// One entry per schedule and local date: another trigger or a late transcript updates it in place, keeping its ID,
/// when it was made, what made it and whether it waits to be announced.
@Test func theSameRunAgainUpdatesItsEntryInPlace() async throws {
    let store = try await recapStore(storeTemporaryDirectory())
    let stored = try await store.storeRecapEntry(RecapSeed.recapAgain, stillCurrent: { true })
    #expect(stored == RecapStored(id: "entry-recap", added: false))
    let entries = try await store.recapEntries().filter { $0.scheduleID == "recap" }
    #expect(entries.count == 1)
    let entry = try #require(entries.first)
    #expect(entry.id == "entry-recap")
    #expect(entry.created == RecapSeed.recapEntry.created)
    #expect(entry.trigger == .wake)
    #expect(entry.notifyPending)
    #expect(entry.updated == storeDate(800))
    #expect(entry.fingerprint == "fp-late")
    #expect(entry.body == RecapSeed.recapAgain.body)

    let next = try await store.storeRecapEntry(RecapSeed.nextRecap, stillCurrent: { true })
    #expect(next == RecapStored(id: "entry-recap-2", added: true))
    #expect(try await store.recapEntries().filter { $0.scheduleID == "recap" }.count == 2)
}

@Test func aPrivacyChangeBeforeTheCommitStoresNothing() async throws {
    let store = try await recapStore(storeTemporaryDirectory())
    let before = try await snapshot(of: store)
    await #expect(throws: TodoPrivacyChanged.self) {
        try await store.storeRecapEntry(RecapSeed.nextRecap, stillCurrent: { false })
    }
    await #expect(throws: TodoPrivacyChanged.self) {
        try await store.storeRecapEntry(RecapSeed.recapAgain, stillCurrent: { false })
    }
    #expect(try await snapshot(of: store) == before)
}

/// A Private mark removes every part of an entry drawn from the marked recording, and only those; the entry is written
/// again on the next run (its fingerprint is cleared).
@Test func aPrivateMarkRemovesOnlyTheMarkedRecordingsParts() async throws {
    let store = try await recapStore(storeTemporaryDirectory())
    let changed = try await store.removeRecapText(marked: [RecapSeed.recording1])
    #expect(changed == 2)
    let recap = try #require(try await store.recapEntry("entry-recap"))
    #expect(recap.body.items.map(\.text) == ["The lantern budget was agreed"])
    #expect(recap.body.notices == [.privateRemoved])
    #expect(recap.fingerprint.isEmpty)
    let prompt = try #require(try await store.recapEntry("entry-prompt"))
    #expect(prompt.body.answer == nil)
    #expect(prompt.body.citations.isEmpty)
    #expect(prompt.body.notices == [.privateRemoved])
    #expect(try await store.recapEntryRecordings() == [RecapSeed.recording2])
    // Nothing left to remove.
    #expect(try await store.removeRecapText(marked: [RecapSeed.recording1]) == 0)
    // No serialized body keeps the marked recording's quote.
    let all = try await store.recapEntries()
    #expect(!all.contains { $0.body.recordings.contains(RecapSeed.recording1) })
}

@Test func anUnquotedTopicSourceIsIndexedAndPurgedAfterReopen() async throws {
    let support = try storeTemporaryDirectory()
    let store = try await recapStore(support)
    let extra = "dev:1:e1:30:0"
    let passages = [RecapSeed.recording1, extra].map { recording in
        TodoPassage(recordingID: recording, ordinal: 0, startOffset: 0, endOffset: 3, date: storeDate(10),
                    text: "Lantern festival.", hash: "hash", recordingRevision: nil, sourceVersion: "v1")
    }
    let items = RecapExtraction.extractive(passages, isAction: { _ in false })
    let summary = try #require(items.first { $0.section == .summary })
    #expect(summary.sources.map(\.recordingID) == [RecapSeed.recording1])
    var entry = RecapSeed.recapEntry
    let kept = RecapSeed.recapBody.items[1]
    entry.body = RecapBody(items: [summary, kept])
    try await store.storeRecapEntry(entry, stillCurrent: { true })
    await store.close()

    let reopened = AssistantStore(support: support, now: { storeDate(20) })
    #expect(try await reopened.recapEntryRecordings().contains(extra))
    #expect(try await reopened.removeRecapText(marked: [extra]) == 1)
    let purged = try #require(try await reopened.recapEntry(entry.id))
    #expect(purged.body.items == [kept])
    #expect(purged.body.notices == [.privateRemoved])
    #expect(try await reopened.recapEntryRecordings().contains(extra) == false)
}

@Test func aDeletedRunRejectsAnInFlightReplacementEvenAfterReopening() async throws {
    let support = try storeTemporaryDirectory()
    let store = try await recapStore(support)
    let original = RecapSeed.recapEntry
    try await store.deleteRecapEntry(original.id)
    await store.close()

    let reopened = AssistantStore(support: support)
    #expect(try await reopened.deletedRecapRuns() == [original.scheduleID: [original.occurrence]])
    await #expect(throws: RecapRunDeleted.self) {
        try await reopened.storeRecapEntry(RecapSeed.recapAgain, stillCurrent: { true })
    }
    #expect(try await reopened.recapEntries() == [RecapSeed.answered])
    #expect(try await reopened.storeRecapEntry(RecapSeed.nextRecap, stillCurrent: { true }).added)
}

@Test func announcingClearsOnlyTheNamedEntries() async throws {
    let store = try await recapStore(storeTemporaryDirectory())
    try await store.storeRecapEntry({ var entry = RecapSeed.nextRecap; entry.notifyPending = true; return entry }(), stillCurrent: { true })
    try await store.markRecapsAnnounced(["entry-recap"])
    let entries = try await store.recapEntries()
    #expect(entries.first { $0.id == "entry-recap" }?.notifyPending == false)
    #expect(entries.first { $0.id == "entry-recap-2" }?.notifyPending == true)
    try await store.deleteRecapEntry("entry-recap-2")
    #expect(try await store.recapEntry("entry-recap-2") == nil)
    #expect(try await store.recapEntryRecordings() == [RecapSeed.recording1, RecapSeed.recording2])
}
#endif
