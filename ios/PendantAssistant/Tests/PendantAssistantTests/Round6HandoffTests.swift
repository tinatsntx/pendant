import Foundation
import PendantAssistant
import PendantModels
import Testing

// Round 6 review findings on PR #28 (Codex blocker 1, minor 9; Gemini 4): one privacy epoch closes the
// gaps between the asynchronous checks, and the last check is synchronous where the text leaves.
// Synthetic data only.

private let morning = Date(timeIntervalSince1970: 1_796_118_060)
private let utc = TimeZone(identifier: "UTC")!
private let id = "dev:1:e1:10:0"

private func source(_ first: UInt32, _ last: UInt32, version: String) -> TranscriptSource {
    TranscriptSource(range: RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: first, last: last),
                     endKnown: true, span: nil, version: version)
}

private func passage(_ text: String, offset: TimeInterval = 0, recording: String = id, source: TranscriptSource?) -> HandoffPassage {
    HandoffPassage(recordingID: recording, recordingStart: morning, offset: offset, date: morning.addingTimeInterval(offset),
                   text: text, source: source)
}

private func temporaryLibrary(epoch: PrivacyEpoch) -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round6-handoff-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support, privacyEpoch: epoch), support)
}

/// Saved transcript versions. `afterReading` runs right after each read: a transcript saved just after
/// the version check, as automatic transcription can.
private final class Versions: TranscriptVersionReading, @unchecked Sendable {
    private let lock = NSLock()
    private var value: [String: String]
    private var hook: (@Sendable () -> Void)?
    init(_ value: [String: String]) { self.value = value }
    func afterReading(_ hook: (@Sendable () -> Void)?) { lock.withLock { self.hook = hook } }
    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        let (read, hook) = lock.withLock { (value.filter { recordingIDs.contains($0.key) }, self.hook) }
        hook?()
        return read
    }
}

/// A reader whose answers a test scripts, read by read, and counts.
private final class ScriptedReader: TranscriptReading, @unchecked Sendable {
    private let lock = NSLock()
    private var days: [[HandoffPassage]]
    private var searches: [[[HandoffPassage]]]
    private(set) var reads = 0
    init(days: [[HandoffPassage]] = [], searches: [[[HandoffPassage]]] = []) {
        self.days = days
        self.searches = searches
    }
    var readCount: Int { lock.withLock { reads } }
    func passages(onDay day: String) async throws -> [HandoffPassage] {
        lock.withLock {
            reads += 1
            return days.count > 1 ? days.removeFirst() : days.first ?? []
        }
    }
    func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] { [] }
    func searchMatches(_ phrase: String, limit: Int) async throws -> [[HandoffPassage]] {
        lock.withLock {
            reads += 1
            return searches.count > 1 ? searches.removeFirst() : searches.first ?? []
        }
    }
}

@Suite struct Round6HandoffTests {
    private func setUp() -> (HandoffComposer, PrivacyEpoch, Versions, URL) {
        let epoch = PrivacyEpoch()
        let (library, support) = temporaryLibrary(epoch: epoch)
        let index = ArchivePageIndex(epoch: epoch)
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: index,
                                       pending: PendingPrivateMarks(epoch: epoch))
        let versions = Versions([id: "v1"])
        return (HandoffComposer(keeperMarks: marks, versions: versions, timeZone: utc, exportEnabled: true), epoch, versions, support)
    }

    // MARK: Codex blocker 1: a transcript saved after the version check is refused.

    @Test func meetingHandoffOnlyReleasesTheExactVerifiedSelectionWhileCurrent() async throws {
        let (composer, epoch, _, support) = setUp()
        defer { try? FileManager.default.removeItem(at: support) }
        let selected = passage("Synthetic meeting.", source: source(10, 12, version: "v1"))
        var other = passage("Other meeting.", source: selected.source!)
        other.offset += 60
        let lines = [MeetingHandoff.Line(id: selected.recordingID, offset: selected.offset,
                                         date: selected.date, text: selected.text)]
        let ready = try await MeetingHandoff.prepare(lines: lines, day: [other, selected],
                                                     readAt: epoch.value, composer: composer)
        let text = try #require(ready.currentText())
        #expect(text.contains("Synthetic meeting."))
        #expect(text.contains("follow-up email"))
        #expect(!text.contains("Other meeting."))
        epoch.advance()
        #expect(ready.currentText() == nil)
        var unverified = selected
        unverified.source?.untrusted = true
        var unknown = selected
        unknown.source?.endKnown = false
        var edited = selected
        edited.text = "Changed"
        for day in [[unverified], [unknown], [edited], [selected, selected], [other]] {
            await #expect(throws: HandoffRefusal.stale) {
                try await MeetingHandoff.prepare(lines: lines, day: day, readAt: epoch.value, composer: composer)
            }
        }
    }

    @Test func aTranscriptSavedAfterTheVersionCheckIsRefused() async throws {
        let (composer, epoch, versions, support) = setUp()
        defer { try? FileManager.default.removeItem(at: support) }
        let payload = try await composer.compose(question: nil, passages: [passage("Synthetic words.", source: source(10, 12, version: "v1"))])
        #expect(try await composer.release(payload) == payload.text)
        // The save lands right after the versions were compared: neither the marks nor the archive
        // changed, and the version read was still "v1". The store moves the epoch at its write.
        versions.afterReading { epoch.advance() }
        #expect(!(await composer.isReleasable(payload)))
        await #expect(throws: HandoffRefusal.stale) { try await composer.release(payload) }
    }

    /// The last check, where the text is handed over (the share sheet as the app takes it, Copy
    /// included, and the Shortcut as its result is built), is synchronous and refuses a save after
    /// `release`.
    @Test func theLastCheckRefusesASaveAfterRelease() async throws {
        let (composer, epoch, _, support) = setUp()
        defer { try? FileManager.default.removeItem(at: support) }
        let payload = try await composer.compose(question: nil, passages: [passage("Synthetic words.", source: source(10, 12, version: "v1"))])
        _ = try await composer.release(payload)
        #expect(composer.isCurrent(payload))
        epoch.advance()
        #expect(!composer.isCurrent(payload))

        struct OneDay: TranscriptReading {
            func passages(onDay day: String) async throws -> [HandoffPassage] {
                [passage("Synthetic words.", source: source(10, 12, version: "v1"))]
            }
            func dailyNote(onDay day: String) async throws -> HandoffNote? { nil }
            func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] { [] }
        }
        let handlers = ShortcutHandlers(reader: OneDay(), composer: composer, timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.today, now: morning)
        let text = try await handlers.release(prepared)
        #expect(try handlers.checkCurrent(prepared, returning: text) == text)
        epoch.advance()
        #expect(throws: ShortcutError.self) { try handlers.checkCurrent(prepared, returning: text) }
    }

    /// The epoch is read before the text is read: a save between the read and composing refuses it.
    @Test func theEpochIsReadBeforeTheText() async throws {
        let (composer, epoch, _, support) = setUp()
        defer { try? FileManager.default.removeItem(at: support) }
        let readAt = composer.epoch()
        let read = [passage("Synthetic words.", source: source(10, 12, version: "v1"))]
        epoch.advance()
        let payload = try await composer.compose(question: nil, passages: read, readAt: readAt)
        #expect(!composer.isCurrent(payload))
        await #expect(throws: HandoffRefusal.stale) { try await composer.release(payload) }
    }

    /// Every privacy write a hand-off depends on refuses it at the last check: a mark written, a hold
    /// added, a scan accepted or failed.
    @Test func everyPrivacyWriteRefusesTheLastCheck() async throws {
        let epoch = PrivacyEpoch()
        let (library, support) = temporaryLibrary(epoch: epoch)
        defer { try? FileManager.default.removeItem(at: support) }
        let index = ArchivePageIndex(epoch: epoch)
        let pending = PendingPrivateMarks(epoch: epoch)
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: index, pending: pending)
        let composer = HandoffComposer(keeperMarks: marks, versions: Versions([id: "v1"]), timeZone: utc, exportEnabled: true)
        let text = [passage("Synthetic words.", source: source(10, 12, version: "v1"))]
        let writes: [@Sendable () throws -> Void] = [
            { try library.setPrivate(true, range: RecordingRange.pages(device: "dev", session: 9, epoch: "e1", first: 1, last: 1)) },
            { pending.hold(PrivateMarkSet(recordingRanges: [RecordingRange.pages(device: "dev", session: 8, epoch: "e1", first: 1, last: 1)]), key: "k") },
            { index.publish(ArchivePageClock(pages: []), from: index.beginScan()) },
            { index.scanFailed(index.beginScan()) },
        ]
        for write in writes {
            let payload = try await composer.compose(question: nil, passages: text)
            #expect(composer.isCurrent(payload))
            try write()
            #expect(!composer.isCurrent(payload))
        }
    }

    /// #32: a new scan can finish between reading the epoch and checking the archive.
    @Test(arguments: [false, true])
    func theLastCheckRejectsAReplacedClock(changed: Bool) async throws {
        let epoch = PrivacyEpoch()
        let index = ArchivePageIndex(epoch: epoch)
        let first = ArchivePageClock(pages: [])
        let range = RecordingRange.pages(device: "dev", session: 1, epoch: "e1", first: 10, last: 12)
        let next = changed ? ArchivePageClock(pages: [], unreadable: [range]) : first
        #expect(index.publish(first, from: index.beginScan()))
        let composer = HandoffComposer(marks: DayMarked(), timeZone: utc,
            archiveGeneration: { index.generation }, epoch: { epoch.value },
            archiveIsCurrent: {
                index.publish(next, from: index.beginScan())
                return index.current != nil
            }, exportEnabled: true)
        let payload = try await composer.compose(question: nil, passages: [passage("Synthetic words.", source: nil)])
        #expect(payload.archiveGeneration != nil)
        #expect(payload.epoch == epoch.value)
        let allowed = composer.isCurrent(payload)
        #expect(index.current == next)
        #expect((payload.epoch != epoch.value) == changed)
        #expect(allowed == !changed)
    }

    /// While a day is marked, the last check also needs an accepted scan to be current.
    @Test func whileADayIsMarkedTheLastCheckNeedsACurrentScan() async throws {
        let current = Flag(true)
        let composer = HandoffComposer(marks: DayMarked(), timeZone: utc, archiveIsCurrent: { current.value }, exportEnabled: true)
        let payload = try await composer.compose(question: nil, passages: [passage("Synthetic words.", source: nil)])
        #expect(payload.archiveGeneration != nil)
        #expect(composer.isCurrent(payload))
        current.set(false)
        #expect(!composer.isCurrent(payload))
    }

    // MARK: Codex minor 9: repeats are dropped only after their snapshots are compared.

    @Test func aRepeatCannotHideASnapshotDisagreement() async throws {
        let composer = HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), timeZone: utc, exportEnabled: true)
        let first = passage("Synthetic words.", offset: 30, source: source(10, 12, version: "v1"))
        let second = passage("Synthetic words.", offset: 30, source: source(10, 14, version: "v2"))
        await #expect(throws: HandoffRefusal.stale) { try await composer.compose(question: nil, passages: [first, second]) }
        // In a search, two hits on the same passage with different snapshots are stale too.
        let reader = ScriptedReader(searches: [[[first], [second]]])
        await #expect(throws: HandoffRefusal.stale) {
            try await TranscriptSearch.eligiblePassages("synthetic", reader: reader, marks: FixedPrivacyMarks(privateIDs: []))
        }
        // The same snapshot twice is one passage.
        let same = ScriptedReader(searches: [[[first], [first]]])
        let found = try await TranscriptSearch.eligiblePassages("synthetic", reader: same, marks: FixedPrivacyMarks(privateIDs: []))
        #expect(found == [first])
    }

    // MARK: Gemini 4: a stale Shortcut reads the transcripts again on each attempt.

    @Test func theShortcutReadsAgainOnEachAttempt() async throws {
        let composer = HandoffComposer(marks: FixedPrivacyMarks(privateIDs: []), timeZone: utc, exportEnabled: true)
        let torn = [passage("Old words.", source: source(10, 12, version: "v1")),
                    passage("New words.", offset: 30, source: source(10, 14, version: "v2"))]
        let settled = [passage("New words.", offset: 30, source: source(10, 14, version: "v2"))]
        let reader = ScriptedReader(days: [torn, settled])
        let handlers = ShortcutHandlers(reader: reader, composer: composer, timeZone: utc)
        let prepared = try await handlers.prepareTranscripts(.today, now: morning)
        #expect(reader.readCount == 2)
        #expect(prepared.payload.text.contains("New words.") && !prepared.payload.text.contains("Old words."))
        // A search is run and checked again too; if it never settles, the action stops with the stale message.
        let searching = ScriptedReader(searches: [[[torn[0]], [passage("Old words.", source: source(10, 14, version: "v2"))]]])
        let search = ShortcutHandlers(reader: searching, composer: composer, timeZone: utc)
        await #expect(throws: ShortcutError.self) { try await search.prepareTranscripts(.search("words"), now: morning) }
        #expect(searching.readCount == 3)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Bool
    init(_ value: Bool) { current = value }
    var value: Bool { lock.withLock { current } }
    func set(_ value: Bool) { lock.withLock { current = value } }
}

/// Marks with a day marked and nothing Private, so a payload depends on the archive.
private struct DayMarked: PrivacyMarks {
    func privateRecordings(among ids: Set<String>) async -> Set<String> { [] }
    func dependsOnArchive() async -> Bool { true }
}
