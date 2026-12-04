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

/// What each saved transcript says about its source, for the Private marks: the archive audio it was
/// made from (`Transcript.knownSourceAudio`) and the span of its own times. A transcript that cannot be
/// read is left out, and the check judges it by its ID alone, failing closed.
struct KeeperTranscriptSources: TranscriptSourceReader {
    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        guard let store = try? KeeperTranscripts.existingStore() else { return [:] }
        var result: [String: TranscriptSource] = [:]
        for id in recordingIDs {
            guard let transcript = try? await store.transcript(for: id) else { continue }
            if let source = Self.source(of: transcript) { result[id] = source }
        }
        return result
    }

    static func source(of transcript: Transcript) -> TranscriptSource? {
        let span = transcript.coveredSpan
        if let audio = transcript.knownSourceAudio {
            let range = RecordingRange(device: audio.device, session: audio.session, epoch: audio.epoch,
                                       start: PagePosition(page: audio.firstPage, packet: audio.firstPacket),
                                       end: PagePosition(page: audio.lastPage, packet: audio.endPacket ?? PagePosition.endOfPage))
            if range.isValid { return TranscriptSource(range: range, endKnown: true, span: span) }
        }
        return TranscriptSource.unknown(transcript.recordingID).map { TranscriptSource(range: $0.range, endKnown: false, span: span) }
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
        try await searchMatches(phrase, limit: limit).flatMap { $0 }
    }

    /// Each match's passages, in hit order, from one store call that searches and reads the matching
    /// segments together (`TranscriptStore.searchMatches`), so a transcript saved meanwhile cannot pair
    /// old offsets with new text. A match across segments brings each of them.
    func searchMatches(_ phrase: String, limit: Int) async throws -> [[HandoffPassage]] {
        try await store.searchMatches(phrase, limit: limit).map { match in
            match.segments.map { Self.passage($0, in: match.transcript) }
        }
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
    /// Why a switch's last write failed, per switch (`key(day:shown:)`, `key(recording:)`), with the
    /// day or recording audio it was for. Kept until a later write for the same day or audio succeeds,
    /// so another change never hides it.
    private var markProblems: [String: MarkProblem] = [:]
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

    private struct MarkProblem {
        var message: String
        var day: (name: String, shown: DateInterval)?
        var range: RecordingRange?
    }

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

    /// Whether the switch for the day as it is listed (`shown`, the interval its passages were grouped
    /// by) shows on: what the owner asked for while that write is under way, else what the marks file
    /// holds for exactly those hours. A mark held only in this process (a failed write) never shows
    /// as on, so the switch never claims a protection that would not survive Keeper closing; the
    /// switch's message says it is protected until then.
    func isPrivate(day: String, shown: DateInterval?) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        guard let shown else { return marks.days.contains(day) }
        if let asked = requested[Self.key(day: day, shown: shown)]?.value { return asked }
        return marks.covers(day: day, shown: shown)
    }

    /// The zones the day is marked in other than as it is listed now, for the switch's footnote.
    func otherZonesMarked(day: String, shown: DateInterval?) -> [String] {
        guard let shown, marksLoaded, marksProblem == nil, !marks.covers(day: day, shown: shown) else { return [] }
        return Set(marks.dayMarks.filter { $0.day == day }.map { $0.timeZone ?? "every time zone" }).sorted()
    }

    /// Whether a recording's switch shows on: what the owner asked for while that write is under way,
    /// else whether the marks file holds any of its audio (`range`, its positions in the archive now).
    func isPrivate(recording range: RecordingRange?) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        guard let range else { return true }
        if let asked = requested[Self.key(recording: range)]?.value { return asked }
        return marks.covers(range: range)
    }

    func markProblem(day: String, shown: DateInterval?) -> String? {
        guard let shown else { return nil }
        return markProblems[Self.key(day: day, shown: shown)]?.message
    }

    /// The failure of any write for this recording's audio, including one made through another switch
    /// before Keeper regrouped the recordings.
    func markProblem(recording range: RecordingRange?) -> String? {
        guard let range else { return nil }
        return markProblems.values.first { $0.range?.overlaps(range) == true }?.message
    }

    /// Marks or unmarks a day as it is listed: `shown` is the absolute interval its passages were
    /// grouped by, from the day the screen read, and `timeZone` the zone it was listed in. The mark
    /// covers exactly that interval. A new mark counts for every export at once, before its write
    /// lands, and for the rest of this process if the write fails (`PendingPrivateMarks`). Turning it
    /// off removes the marks on that day name that cover `shown`, held or saved; a mark made as listed
    /// in another zone stays.
    func setPrivate(_ value: Bool, day: String, shown: DateInterval, timeZone: String) {
        let key = Self.key(day: day, shown: shown)
        let mark = PrivateMarkSet(dayMarks: [PrivateDayMark(day: day, timeZone: timeZone, shown: shown)])
        if !value { services?.pendingMarks.releaseDay(day, covering: shown) }
        changeMark(key: key, value: value, hold: value ? mark : nil, day: (day, shown), range: nil) { library in
            try library.setPrivate(value, day: day, shown: shown, timeZone: timeZone)
        }
    }

    /// Marks or unmarks a recording's audio: `range` is its positions in the archive now. Turning it
    /// off removes exactly that audio from every mark, held or saved, so a mark that also covers
    /// another recording, a page shared with a neighbour split mid-page included, keeps that audio.
    func setPrivate(_ value: Bool, recording range: RecordingRange) {
        let key = Self.key(recording: range)
        if !value { services?.pendingMarks.subtract(range) }
        changeMark(key: key, value: value, hold: value ? PrivateMarkSet(recordingRanges: [range]) : nil, day: nil, range: range) { library in
            try library.setPrivate(value, range: range)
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

    /// A day switch is the day as listed with those exact hours; a recording switch is its exact audio.
    private static func key(day: String, shown: DateInterval) -> String {
        "d:\(day)|\(shown.start.timeIntervalSinceReferenceDate)|\(shown.end.timeIntervalSinceReferenceDate)"
    }
    private static func key(recording range: RecordingRange) -> String {
        "r:\(range.device):\(range.session):\(range.epoch)|\(range.start.page).\(range.start.packet)-\(range.end.page).\(range.end.packet)"
    }

    /// Writes a mark change off the main actor, after any mark change still being written, then
    /// reloads. Turning a switch on holds its mark in `PendingPrivateMarks` from now until a read of the
    /// file shows it (or the owner turns it off). A failed write keeps the hold for the rest of this
    /// process, the switch goes back to what the file holds, and its message says the mark was not
    /// saved and is protected only until Keeper closes. Holds are never written anywhere else, so a
    /// full disk cannot fail a second time. Turning a switch off drops its holds at once.
    private func changeMark(key: String, value: Bool, hold: PrivateMarkSet?, day: (String, DateInterval)?,
                            range: RecordingRange?, _ edit: @escaping @Sendable (AssistantLibrary) throws -> Void) {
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
            if let reason = await Self.write(edit, to: library) {
                let because = reason.hasSuffix(".") ? reason : reason + "."
                let message = value
                    ? "Private wasn't saved: \(because) It's protected until Keeper closes. Try again."
                    : "Private wasn't turned off: \(because) Try again."
                markProblems[key] = MarkProblem(message: message, day: day, range: range)
            } else {
                markProblems[key] = nil
                // A successful change settles earlier failures for the same hours or audio.
                if !value, let range { markProblems = markProblems.filter { $0.value.range?.overlaps(range) != true } }
                if !value, let day {
                    markProblems = markProblems.filter { problem in
                        guard let failed = problem.value.day else { return true }
                        return !(failed.name == day.0 && failed.shown.start >= day.1.start && failed.shown.end <= day.1.end)
                    }
                }
            }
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
        // While a day is marked, the check needs a current archive index; check new recordings first.
        if await services.marks.unavailable() != nil { await KeeperMedia.ensurePrivacyIndex() }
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
