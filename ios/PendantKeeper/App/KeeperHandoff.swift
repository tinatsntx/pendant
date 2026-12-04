import Foundation
import Observation
import PendantAssistant
import PendantModels
import PendantTranscripts

/// The one `TranscriptStore` per process. The Today and Recordings tabs, the automatic transcription
/// queue and the Shortcuts actions all share it, because the store must be the only writer of its
/// folder (its own rule) and the Shortcuts actions run in the app's process.
///
/// The store names days in the iPhone's time zone and follows it when it changes, for display and for
/// the days Shortcuts select. Privacy never depends on this: a day mark stores the absolute interval
/// the owner saw (`PrivateDayMark`), and the check reads no zone.
enum KeeperTranscripts {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var opened: (path: String, store: TranscriptStore)?
    nonisolated(unsafe) private static var zoneObserver: (any NSObjectProtocol)?
    /// The last zone-following run started. Runs are chained so two never move the store at once.
    nonisolated(unsafe) private static var following: Task<Void, Never>?

    static var directory: URL? {
        (try? SyncJournalStore.defaultDirectory())?.appending(path: "Transcript Library", directoryHint: .isDirectory)
    }

    /// The store for `directory`, opened once. `prepare` runs before the first open only.
    static func store(at directory: URL, prepare: () throws -> Void) throws -> TranscriptStore {
        let (store, wasOpen) = try lock.withLock { () throws -> (TranscriptStore, Bool) in
            let path = directory.standardizedFileURL.path
            if let opened, opened.path == path { return (opened.store, true) }
            try prepare()
            let store = try TranscriptStore(directory: directory, timeZone: .current)
            opened = (path, store)
            if zoneObserver == nil {
                zoneObserver = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil) { _ in
                    Task { await followCurrentTimeZone() }
                }
            }
            return (store, false)
        }
        // In case the change notification was missed.
        if wasOpen { Task { await followCurrentTimeZone() } }
        return store
    }

    /// The store if the library exists. Never creates the folder: a Shortcut run before Keeper has
    /// transcribed anything finds no transcripts.
    static func existingStore() throws -> TranscriptStore? {
        if let current = lock.withLock({ opened?.store }) {
            Task { await followCurrentTimeZone() }
            return current
        }
        guard let directory, FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return try store(at: directory, prepare: {})
    }

    /// Moves the open store to the iPhone's current zone if it changed, after any run still going, so
    /// the days it lists and the days Shortcuts select agree. Called when the system zone changes, when
    /// the store is fetched, and before each hand-off or Shortcuts run. A failed move leaves the store
    /// in its old zone (`TranscriptStore.setTimeZone`), and the next run tries again.
    static func followCurrentTimeZone() async {
        let run: Task<Void, Never> = lock.withLock {
            let previous = following
            let next = Task {
                await previous?.value
                await followNow()
            }
            following = next
            return next
        }
        await run.value
    }

    private static func followNow() async {
        guard let store = lock.withLock({ opened?.store }) else { return }
        NSTimeZone.resetSystemTimeZone()
        let zone = TimeZone.current
        guard await store.timeZone.identifier != zone.identifier else { return }
        try? await store.setTimeZone(zone)
    }
}

/// The audio archive's recordings as of its last refresh (`KeeperMedia.update`), for the privacy
/// check. Nil until the archive has been indexed in this run, and the check then falls back to the
/// transcripts (`RecordingCoverageResolver`).
enum KeeperArchiveRecordings {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: [ArchivedRecording]?

    static func publish(_ recordings: [ArchivedRecording]) {
        lock.withLock { current = recordings }
    }

    static var recordings: [ArchivedRecording]? { lock.withLock { current } }
}

/// What each recording covers, for the Private marks: from the audio archive as last indexed, joined
/// with what its saved transcript says, or from the transcript widened by an allowance when the archive
/// cannot place it (`RecordingCoverageResolver`). Absolute times and page numbers only.
struct KeeperRecordingCoverage: RecordingCoverageSource {
    func coverage(of recordingIDs: Set<String>) async -> [String: RecordingCoverage] {
        var transcripts: [String: TranscriptExtent] = [:]
        if let store = try? KeeperTranscripts.existingStore() {
            for id in recordingIDs {
                guard let transcript = try? await store.transcript(for: id) else { continue }
                transcripts[id] = TranscriptExtent(span: transcript.coveredSpan, lastPage: Self.lastPage(of: transcript))
            }
        }
        return RecordingCoverageResolver.coverage(of: recordingIDs, archive: KeeperArchiveRecordings.recordings,
                                                  transcripts: transcripts)
    }

    /// The last archive page a transcript was made from. Keeper writes the source revision as
    /// `first:last:pageCount` (`KeeperAutoTranscription.input`).
    static func lastPage(of transcript: Transcript) -> UInt32? {
        guard let revision = transcript.sourceRevision?.revision else { return nil }
        let parts = revision.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        return UInt32(parts[1])
    }
}

/// `TranscriptReading` over the transcript store, for hand-offs and Shortcuts.
struct KeeperTranscriptReader: TranscriptReading {
    let store: TranscriptStore

    func passages(onDay day: String) async throws -> [HandoffPassage] {
        let detail = try await store.transcriptDay(day)
        var transcripts: [String: Transcript?] = [:]
        // Each recording's segments by start offset, built once, so a day is linear in its passages.
        var segmentsByOffset: [String: [TimeInterval: TranscriptSegment]] = [:]
        var result: [HandoffPassage] = []
        for passage in detail.passages {
            if transcripts[passage.recordingID] == nil {
                let transcript = try await store.transcript(for: passage.recordingID)
                transcripts[passage.recordingID] = transcript
                segmentsByOffset[passage.recordingID] = Dictionary(
                    (transcript?.segments ?? []).map { ($0.startOffset, $0) }, uniquingKeysWith: { first, _ in first })
            }
            let transcript = transcripts[passage.recordingID] ?? nil
            let segment = segmentsByOffset[passage.recordingID]?[passage.offset]
            result.append(HandoffPassage(recordingID: passage.recordingID,
                                         recordingStart: transcript?.recordingStart ?? passage.date,
                                         offset: passage.offset, endOffset: segment?.endOffset,
                                         date: passage.date, text: passage.text))
        }
        return result
    }

    func dailyNote(onDay day: String) async throws -> HandoffNote? {
        let detail = try await store.transcriptDay(day)
        guard let summary = detail.summary else { return nil }
        return HandoffNote(day: day, text: summary.text, sources: Set(detail.passages.map(\.recordingID)))
    }

    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] {
        let hits = try await store.search(phrase, limit: limit)
        return try await passages(for: hits)
    }

    /// The full passages behind search hits, in hit order. A search returns one hit per occurrence,
    /// so a passage with several matches is listed once; a match across segments brings each of them.
    func passages(for hits: [TranscriptSearchHit]) async throws -> [HandoffPassage] {
        var transcripts: [String: Transcript?] = [:]
        var result: [HandoffPassage] = []
        var seen: Set<String> = []
        for hit in hits {
            if transcripts[hit.recordingID] == nil { transcripts[hit.recordingID] = try await store.transcript(for: hit.recordingID) }
            guard let transcript = transcripts[hit.recordingID] ?? nil else { continue }
            // A phrase can run across segments: every segment from the match's first to its last.
            for segment in transcript.segments(for: hit) {
                guard seen.insert("\(segment.startOffset)|\(hit.recordingID)").inserted else { continue }
                result.append(Self.passage(segment, in: transcript))
            }
        }
        return result
    }

    /// Every passage of one recording.
    func passages(ofRecording id: String) async throws -> [HandoffPassage] {
        guard let transcript = try await store.transcript(for: id) else { return [] }
        return transcript.segments.map { Self.passage($0, in: transcript) }
    }

    static func passage(_ segment: TranscriptSegment, in transcript: Transcript) -> HandoffPassage {
        HandoffPassage(recordingID: transcript.recordingID, recordingStart: transcript.recordingStart,
                       offset: segment.startOffset, endOffset: segment.endOffset,
                       date: segment.wallClockStart ?? transcript.recordingStart.addingTimeInterval(segment.startOffset),
                       text: segment.text)
    }
}

/// The Private marks and AI notes as the screens show them, kept in step with Assistant Library.
/// `revision` changes after every change, including AI notes saved from Shortcuts, so Today reloads.
@MainActor
@Observable
final class KeeperAIState {
    static let shared = KeeperAIState(services: AIServices.shared)

    private let services: AIServices?
    private(set) var marks = PrivateMarkSet()
    private(set) var notes: [AINote] = []
    /// Why the marks could not be read. Until fixed, every recording counts as Private.
    private(set) var marksProblem: String?
    private(set) var notesProblem: String?
    /// Why a switch's last write failed, per switch ("d:" + day or "r:" + ID). Kept until a later write
    /// for the same switch succeeds, so another change never hides it.
    private(set) var markProblems: [String: String] = [:]
    /// Why the last AI-note deletion failed.
    private(set) var noteChangeProblem: String?
    private(set) var revision = 0

    init(services: AIServices?) {
        self.services = services
        reload()
    }

    /// Whether the marks have been read once. Until then every day and recording shows as Private and
    /// the switches wait, so a switch is never shown off for a day that is marked.
    private(set) var marksLoaded = false
    private var reloading = false
    private var reloadAgain = false
    /// The last mark change started, so mark changes reach the file in the order the owner made them.
    /// Marks have their own queue (and their own lock in Assistant Library), so a mark never waits
    /// behind an AI-notes write of up to 8 MB.
    private var lastMarkChange: Task<Void, Never>?
    /// The last AI-notes change started.
    private var lastNoteChange: Task<Void, Never>?
    /// What the owner last asked for, per switch, and the change number that asked. The switches show
    /// it until a read made after that change has finished, so a read that started earlier cannot flip
    /// a switch back.
    private var requested: [String: (value: Bool, change: Int)] = [:]
    /// Numbers mark changes as they are made, and counts those whose write has finished.
    private var changesMade = 0
    private var changesWritten = 0

    /// What one read of Assistant Library found.
    private struct Loaded: Sendable {
        var marks: PrivateMarkSet?
        var marksProblem: String?
        var notes: [AINote]?
        var notesProblem: String?
    }

    /// Reads the marks and AI notes off the main actor (the AI notes may be up to 8 MB). Calls made
    /// while a read is running are coalesced into one more read after it.
    func reload() {
        guard let library = services?.library else {
            marksProblem = "Keeper's support folder could not be found, so every recording stays on this iPhone."
            marksLoaded = true
            return
        }
        if reloading {
            reloadAgain = true
            return
        }
        reloading = true
        Task {
            repeat {
                reloadAgain = false
                // Every change written before this read started is in what it reads.
                let written = changesWritten
                let loaded = await Self.load(library)
                apply(loaded, written: written)
            } while reloadAgain
            reloading = false
        }
    }

    private nonisolated static func load(_ library: AssistantLibrary) async -> Loaded {
        var loaded = Loaded()
        do {
            loaded.marks = try library.loadPrivateMarks()
        } catch {
            loaded.marksProblem = "Private marks could not be read, so every recording stays on this iPhone. \(AssistantLibrary.describe(error))"
        }
        do {
            loaded.notes = try library.loadAINotes()
        } catch {
            loaded.notesProblem = "AI notes could not be read. \(AssistantLibrary.describe(error))"
        }
        return loaded
    }

    private func apply(_ loaded: Loaded, written: Int) {
        requested = requested.filter { $0.value.change > written }
        if let marks = loaded.marks {
            self.marks = marks
            // A mark the file now holds no longer needs holding (`PendingPrivateMarks`), unless its
            // switch's latest write had not finished when this read started.
            services?.pendingMarks.settle(with: marks, waiting: Set(requested.keys))
        }
        marksProblem = loaded.marksProblem
        if let notes = loaded.notes { self.notes = notes }
        notesProblem = loaded.notesProblem
        marksLoaded = true
        revision += 1
    }

    /// Whether the day as it is listed (`shown`, the interval its passages were grouped by) is Private:
    /// a mark on that day name covers all of it, or a mark the owner made is still being written.
    func isPrivate(day: String, shown: DateInterval?) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        let key = Self.key(day: day)
        if let asked = requested[key]?.value { return asked }
        if services?.pendingMarks.isHeld(key: key) == true { return true }
        guard let shown else { return marks.days.contains(day) }
        return marks.covers(day: day, shown: shown)
    }

    /// The zones the day is marked in other than as it is listed now, for the switch's footnote.
    func otherZonesMarked(day: String, shown: DateInterval?) -> [String] {
        guard let shown, marksLoaded, marksProblem == nil, !marks.covers(day: day, shown: shown) else { return [] }
        return Set(marks.dayMarks.filter { $0.day == day }.map { $0.timeZone ?? "every time zone" }).sorted()
    }

    /// Whether a recording is Private: marked by its ID, or one of its pages is in a marked recording's
    /// pages, or a mark the owner made is still being written.
    func isPrivate(recording id: String, pages: RecordingPages?) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        let key = Self.key(recording: id)
        if let asked = requested[key]?.value { return asked }
        if services?.pendingMarks.isHeld(key: key) == true { return true }
        return marks.covers(recording: id, pages: pages)
    }

    func markProblem(day: String) -> String? { markProblems[Self.key(day: day)] }
    func markProblem(recording id: String) -> String? { markProblems[Self.key(recording: id)] }

    /// Marks or unmarks a day as it is listed: `shown` is the absolute interval its passages were
    /// grouped by, from the day the screen read, and `timeZone` the zone it was listed in. The mark
    /// covers exactly that interval. A new mark counts for every export at once, before its write
    /// lands, and keeps counting if the write fails (`PendingPrivateMarks`).
    func setPrivate(_ value: Bool, day: String, shown: DateInterval, timeZone: String) {
        let key = Self.key(day: day)
        let mark = PrivateMarkSet(dayMarks: [PrivateDayMark(day: day, timeZone: timeZone, shown: shown)])
        changeMark(key: key, value: value, hold: value ? mark : nil) { library in
            if value {
                try library.setPrivate(true, day: day, shown: shown, timeZone: timeZone)
            } else {
                try library.unmarkDay(day)
            }
        }
    }

    /// Marks or unmarks a recording. `pages` are its archive pages now: a mark keeps its last page, so
    /// it keeps covering them after Keeper regroups recordings, and unmarking also removes any other
    /// recording's mark that covers them.
    func setPrivate(_ value: Bool, recording id: String, pages: RecordingPages?) {
        let key = Self.key(recording: id)
        let lastPage = pages?.last
        var mark = PrivateMarkSet(recordings: [id])
        if let lastPage { mark.lastPages[id] = lastPage }
        if !value, let current = pages ?? RecordingPages(recordingID: id) {
            services?.pendingMarks.releaseRecordings(overlapping: current)
        }
        changeMark(key: key, value: value, hold: value ? mark : nil) { library in
            try library.setPrivate(value, recording: id, lastPage: value ? lastPage : nil, pages: pages)
        }
    }

    func deleteNote(_ id: String) {
        guard let library = services?.library else { return }
        let previous = lastNoteChange
        lastNoteChange = Task {
            await previous?.value
            noteChangeProblem = await Self.write({ try $0.deleteAINote(id: id) }, to: library)
            reload()
        }
    }

    func notes(on day: String) -> [AINote] { notes.filter { $0.day == day } }

    /// Days with AI notes matching a phrase, or every such day for an empty phrase.
    nonisolated static func noteDays(_ phrase: String) async -> [String] {
        let notes = await MainActor.run { shared.notes }
        return phrase.isEmpty ? Array(Set(notes.map(\.day))) : AINoteRules.days(matching: phrase, in: notes)
    }

    private static func key(day: String) -> String { "d:" + day }
    private static func key(recording id: String) -> String { "r:" + id }

    /// Writes a mark change off the main actor, after any mark change still being written, then
    /// reloads. Turning a switch on holds its mark in `PendingPrivateMarks` from now until a read of the
    /// file shows it (or the owner turns the switch off); a failed write keeps the hold and the error.
    /// Turning a switch off drops its hold at once: the owner asked for it.
    private func changeMark(key: String, value: Bool, hold: PrivateMarkSet?,
                            _ edit: @escaping @Sendable (AssistantLibrary) throws -> Void) {
        guard let services else { return }
        let library = services.library
        changesMade += 1
        let number = changesMade
        requested[key] = (value, number)
        if let hold {
            services.pendingMarks.hold(hold, key: key)
        } else {
            services.pendingMarks.release(key: key)
        }
        let previous = lastMarkChange
        lastMarkChange = Task {
            await previous?.value
            markProblems[key] = await Self.write(edit, to: library)
            changesWritten = number
            reload()
        }
    }

    private nonisolated static func write(_ edit: @Sendable (AssistantLibrary) throws -> Void, to library: AssistantLibrary) async -> String? {
        do {
            try edit(library)
            return nil
        } catch {
            return AssistantLibrary.describe(error)
        }
    }

    /// Composes the text for a hand-off, reading the selection now (a search is run again). Every
    /// passage goes through the shared source check.
    func compose(_ selection: HandoffSelection, question: String, includeDailyNote: Bool) async throws -> HandoffPayload {
        guard let services else { throw HandoffRefusal.nothingSelected }
        guard let store = try KeeperTranscripts.existingStore() else { throw HandoffRefusal.nothingSelected }
        await KeeperTranscripts.followCurrentTimeZone()
        let read = try await selection.read(from: KeeperTranscriptReader(store: store), marks: services.marks,
                                            includeDailyNote: includeDailyNote)
        return try await services.composer.compose(question: question, passages: read.passages, notes: read.notes)
    }

    /// Whether a payload may leave now: composed under the revision that holds now, and none of its
    /// recordings Private under the marks and coverage as they stand now
    /// (`HandoffComposer.isReleasable`).
    func isReleasable(_ payload: HandoffPayload) async -> Bool {
        guard let services else { return false }
        return await services.composer.isReleasable(payload)
    }
}
