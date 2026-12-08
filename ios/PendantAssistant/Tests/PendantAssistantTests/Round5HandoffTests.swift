import Foundation
import PendantAssistant
import PendantModels
import Testing

// Round 5 review findings on PR #28 (Codex 1, 3 and 8): hand-off text and every fact used to judge it
// come from one snapshot, and release refuses the snapshot if anything it depended on changed.
// Synthetic data only.

private let morning = Date(timeIntervalSince1970: 1_796_118_060)
private let utc = TimeZone(identifier: "UTC")!
private let id = "dev:1:e1:10:0"

private func pages(_ first: UInt32, _ last: UInt32) -> RecordingRange {
    RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: first, last: last)
}

private func source(_ first: UInt32, _ last: UInt32, version: String?) -> TranscriptSource {
    TranscriptSource(range: pages(first, last), endKnown: true, span: nil, version: version)
}

private func passage(_ text: String, offset: TimeInterval = 0, endOffset: TimeInterval? = nil, recording: String = id,
                     source: TranscriptSource?) -> HandoffPassage {
    HandoffPassage(recordingID: recording, recordingStart: morning, offset: offset, endOffset: endOffset,
                   date: morning.addingTimeInterval(offset.isFinite ? min(max(offset, 0), 1e8) : 0), text: text, source: source)
}

private func temporaryLibrary() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round5-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support), support)
}

/// Saved transcript versions a test can change, as when a transcript is saved again.
private final class Versions: TranscriptVersionReading, @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: String]
    init(_ value: [String: String]) { self.value = value }
    func set(_ id: String, _ version: String?) { lock.withLock { value[id] = version } }
    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        lock.withLock { value.filter { recordingIDs.contains($0.key) } }
    }
}

/// A counter a test moves: the archive's generation or the marks' revision.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt64 = 0
    var value: UInt64 { lock.withLock { count } }
    func bump() { lock.withLock { count += 1 } }
}

/// Sources by ID that disagree with the snapshots, to show the check never looks a transcript up again.
private struct LookupSources: TranscriptSourceReader {
    var value: [String: TranscriptSource]
    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] { value }
}

@Suite struct Round5HandoffTests {
    private func composer(_ marks: StoredPrivacyMarks, versions: Versions) -> HandoffComposer {
        HandoffComposer(keeperMarks: marks, versions: versions, timeZone: utc, exportEnabled: true)
    }

    // MARK: Codex 1: the text and its source come from one snapshot.

    /// The check judges the source read with the text. A lookup by ID that says otherwise, either way,
    /// changes nothing.
    @Test func theCheckJudgesTheSnapshotReadWithTheText() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, range: pages(20, 25))
        // Looked up by ID, the transcript ends before the mark; as read with its text, it reaches it.
        let narrowLookup = StoredPrivacyMarks(library: library, transcripts: LookupSources(value: [id: source(10, 12, version: "x")]),
                                              archive: ArchivePageIndex())
        let wide = passage("Synthetic words.", source: source(10, 22, version: "v1"))
        await #expect(throws: HandoffRefusal.everythingPrivate(leftOut: 1)) {
            try await composer(narrowLookup, versions: Versions([id: "v1"])).compose(question: nil, passages: [wide])
        }
        // Looked up, it reaches the mark; as read, it does not: it may leave.
        let wideLookup = StoredPrivacyMarks(library: library, transcripts: LookupSources(value: [id: source(10, 22, version: "x")]),
                                            archive: ArchivePageIndex())
        let versions = Versions([id: "v1"])
        let narrow = passage("Synthetic words.", source: source(10, 12, version: "v1"))
        let handoff = composer(wideLookup, versions: versions)
        let payload = try await handoff.compose(question: nil, passages: [narrow])
        #expect(payload.snapshots == [id: source(10, 12, version: "v1")])
        #expect(try await handoff.release(payload) == payload.text)
        // A passage without a snapshot, under a composer that checks versions, is judged by its ID alone.
        await #expect(throws: HandoffRefusal.everythingPrivate(leftOut: 1)) {
            try await handoff.compose(question: nil, passages: [passage("Synthetic words.", source: nil)])
        }
    }

    /// Saving the transcript again after it was read refuses release; the owner composes again.
    @Test func releaseRefusesATranscriptSavedAgainSinceItWasRead() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = StoredPrivacyMarks(library: library, transcripts: LookupSources(value: [:]), archive: ArchivePageIndex())
        let versions = Versions([id: "v1"])
        let handoff = composer(marks, versions: versions)
        let payload = try await handoff.compose(question: nil, passages: [passage("Synthetic words.", source: source(10, 12, version: "v1"))])
        #expect(await handoff.isReleasable(payload))
        versions.set(id, "v2")
        await #expect(throws: HandoffRefusal.stale) { try await handoff.release(payload) }
        versions.set(id, nil)
        await #expect(throws: HandoffRefusal.stale) { try await handoff.release(payload) }
        versions.set(id, "v1")
        #expect(try await handoff.release(payload) == payload.text)
    }

    /// Two different snapshots of one recording in one read mean it changed while it was read.
    @Test func twoSnapshotsOfOneRecordingAreStale() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let marks = StoredPrivacyMarks(library: library, transcripts: LookupSources(value: [:]), archive: ArchivePageIndex())
        let handoff = composer(marks, versions: Versions([id: "v2"]))
        let first = passage("First words.", source: source(10, 12, version: "v1"))
        let second = passage("Second words.", offset: 30, source: source(10, 14, version: "v2"))
        await #expect(throws: HandoffRefusal.stale) { try await handoff.compose(question: nil, passages: [first, second]) }
        // So do a passage and the day's note that disagree.
        let note = HandoffNote(day: "2026-12-01", text: "A synthetic note.", sources: [id], snapshots: [id: source(10, 14, version: "v2")])
        await #expect(throws: HandoffRefusal.stale) { try await handoff.compose(question: nil, passages: [first], notes: [note]) }
    }

    /// The day's note is judged on the snapshots read with it.
    @Test func theDailyNoteIsJudgedOnItsSnapshots() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        try library.setPrivate(true, range: pages(20, 25))
        let other = "dev:1:e1:30:0"
        let marks = StoredPrivacyMarks(library: library, transcripts: LookupSources(value: [:]), archive: ArchivePageIndex())
        let handoff = composer(marks, versions: Versions([id: "v1", other: "w1"]))
        let reachesMark = HandoffNote(day: "2026-12-01", text: "A synthetic note.", sources: [id, other],
                                      snapshots: [id: source(10, 22, version: "v1"), other: source(30, 31, version: "w1")])
        let clear = passage("Other words.", recording: other, source: source(30, 31, version: "w1"))
        let payload = try await handoff.compose(question: nil, passages: [clear], notes: [reachesMark])
        #expect(payload.leftOutPrivate == 1)
        #expect(payload.sourceRecordingIDs == [other])
        #expect(!payload.text.contains("A synthetic note."))
    }

    // MARK: Codex 3: an archive change refuses release while a day is marked.

    @Test func anArchiveChangeBeforeReleaseRefusesWhileADayIsMarked() async throws {
        let (library, support) = temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: support) }
        let archive = Counter()
        let index = ArchivePageIndex(archiveGeneration: { archive.value })
        let span = DateInterval(start: morning, duration: 60)
        index.publish(ArchivePageClock(pages: (10...12).map {
            ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: $0, span: span)
        }), from: index.beginScan())
        let marks = StoredPrivacyMarks(library: library, transcripts: LookupSources(value: [:]), archive: index)
        let handoff = composer(marks, versions: Versions([id: "v1"]))
        let text = passage("Synthetic words.", source: source(10, 12, version: "v1"))

        // No day marked: an archive change does not matter.
        let unmarked = try await handoff.compose(question: nil, passages: [text])
        #expect(unmarked.archiveGeneration == nil)
        archive.bump()
        #expect(handoff.isCurrent(unmarked))

        // A day marked (not this one): a page committed after composing refuses the text, at once and
        // synchronously, before any scan or consumer runs.
        try library.setPrivate(true, day: "2027-01-05", timeZone: utc)
        index.publish(ArchivePageClock(pages: (10...12).map {
            ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: $0, span: span)
        }), from: index.beginScan())
        let marked = try await handoff.compose(question: nil, passages: [text])
        #expect(marked.archiveGeneration != nil)
        #expect(handoff.isCurrent(marked))
        #expect(await handoff.isReleasable(marked))
        archive.bump()
        #expect(!handoff.isCurrent(marked))
        #expect(!(await handoff.isReleasable(marked)))
        await #expect(throws: HandoffRefusal.self) { try await handoff.release(marked) }
    }

    /// The Shortcut's last check runs synchronously after release: a mark change between them refuses.
    @Test func theShortcutChecksOnceMoreRightBeforeReturning() async throws {
        let revision = Counter()
        let composer = HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), revision: { revision.value }, timeZone: utc, exportEnabled: true)
        struct OneDay: TranscriptReading {
            func passages(onDay day: String) async throws -> [HandoffPassage] {
                [passage("Synthetic words.", source: nil)]
            }
            func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
            func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] { [] }
        }
        let handlers = ShortcutHandlers(reader: OneDay(), composer: composer, timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.today, now: morning)
        _ = try await handlers.release(prepared)
        try handlers.checkCurrent(prepared)
        revision.bump()
        #expect(throws: ShortcutError.self) { try handlers.checkCurrent(prepared) }
    }

    // MARK: Codex 8: malformed offsets are left out, never trapped on.

    @Test func malformedOffsetsAreLeftOutNotTrappedOn() async throws {
        let handoff = HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), timeZone: utc, exportEnabled: true)
        let good = passage("Good words.", offset: 61, source: nil)
        let bad = [passage("Huge offset.", offset: 1e300, source: nil),
                   passage("Infinite offset.", offset: .infinity, source: nil),
                   passage("No offset.", offset: .nan, source: nil),
                   passage("Negative offset.", offset: -5, source: nil),
                   passage("Ends before it starts.", offset: 30, endOffset: 10, source: nil),
                   passage("Huge end.", offset: 30, endOffset: 1e300, source: nil)]
        let payload = try await handoff.compose(question: nil, passages: [good] + bad)
        #expect(payload.passageCount == 1)
        #expect(payload.leftOutPrivate == bad.count)
        #expect(payload.text.contains("at 1:01] Good words."))
        await #expect(throws: HandoffRefusal.everythingPrivate(leftOut: bad.count)) {
            try await handoff.compose(question: nil, passages: bad)
        }
    }
}
