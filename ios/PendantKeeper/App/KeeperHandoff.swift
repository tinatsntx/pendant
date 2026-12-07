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
            // Every transcript save advances the privacy epoch at the write itself.
            let store = try TranscriptStore(directory: directory, timeZone: .current,
                                            privacyChanged: { PrivacyEpoch.shared.advance() })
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

/// What each saved transcript says about its source, for the outbound gate's Private check: the archive
/// audio it was made from, checked against its ID and source revision (`TranscriptSource.checked`), and
/// the span of its own times. A transcript that cannot be read is left out, and the check judges it by
/// its ID alone, failing closed. Hand-offs and Shortcuts never use this: they judge the snapshot read
/// with their text (`KeeperTranscriptReader`).
struct KeeperTranscriptSources: TranscriptSourceReader {
    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        guard let store = try? KeeperTranscripts.existingStore() else { return [:] }
        var result: [String: TranscriptSource] = [:]
        for id in recordingIDs {
            guard let snapshot = try? await store.snapshot(for: id) else { continue }
            if let source = Self.source(of: snapshot) { result[id] = source }
        }
        return result
    }

    /// A snapshot's source, with its version. Contradictory provenance is untrusted and never leaves.
    static func source(of snapshot: TranscriptSnapshot) -> TranscriptSource? {
        let transcript = snapshot.transcript
        let audio = transcript.sourceAudio.map {
            TranscriptSource.SavedAudio(device: $0.device, session: $0.session, epoch: $0.epoch, firstPage: $0.firstPage,
                                        firstPacket: $0.firstPacket, lastPage: $0.lastPage, endPacket: $0.endPacket)
        }
        return TranscriptSource.checked(recordingID: transcript.recordingID, audio: audio,
                                        revision: transcript.sourceRevision?.revision, span: transcript.coveredSpan,
                                        version: snapshot.version)
    }
}

/// The current version of saved transcripts, read in one store call, for the check at release.
struct KeeperTranscriptVersions: TranscriptVersionReading {
    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        guard let store = try? KeeperTranscripts.existingStore() else { return [:] }
        return await store.versions(of: recordingIDs)
    }
}

/// `TranscriptReading` over the transcript store, for hand-offs and Shortcuts. Every passage carries the
/// snapshot of the saved transcript it was read from (`HandoffPassage.source`), read in the same store
/// call as its text, so the check judges exactly the transcript quoted.
struct KeeperTranscriptReader: TranscriptReading {
    let store: TranscriptStore

    func passages(onDay day: String) async throws -> [HandoffPassage] {
        try await self.day(day, includeNote: false).passages
    }

    func dailyNote(onDay day: String) async throws -> HandoffNote? {
        try await self.day(day, includeNote: true).note
    }

    /// The day's passages and note from one store call (`TranscriptStore.daySnapshot`).
    func day(_ day: String, includeNote: Bool) async throws -> (passages: [HandoffPassage], note: HandoffNote?) {
        let read = try await store.daySnapshot(day)
        var sources: [String: TranscriptSource] = [:]
        // Each recording's segments by start offset, built once, so a day is linear in its passages.
        var segmentsByOffset: [String: [TimeInterval: TranscriptSegment]] = [:]
        for (id, snapshot) in read.transcripts {
            sources[id] = KeeperTranscriptSources.source(of: snapshot)
            segmentsByOffset[id] = Dictionary(snapshot.transcript.segments.map { ($0.startOffset, $0) },
                                              uniquingKeysWith: { first, _ in first })
        }
        var passages: [HandoffPassage] = []
        for passage in read.day.passages {
            let transcript = read.transcripts[passage.recordingID]?.transcript
            let segment = segmentsByOffset[passage.recordingID]?[passage.offset]
            passages.append(HandoffPassage(recordingID: passage.recordingID,
                                           recordingStart: transcript?.recordingStart ?? passage.date,
                                           offset: passage.offset, endOffset: segment?.endOffset,
                                           date: passage.date, text: passage.text, source: sources[passage.recordingID]))
        }
        guard includeNote, let summary = read.day.summary else { return (passages, nil) }
        let ids = Set(read.day.passages.map(\.recordingID))
        return (passages, HandoffNote(day: day, text: summary.text, sources: ids, snapshots: sources.filter { ids.contains($0.key) }))
    }

    func search(_ phrase: String, limit: Int) async throws -> [HandoffPassage] {
        try await searchMatches(phrase, limit: limit).flatMap { $0 }
    }

    /// Each match's passages, in hit order, from one store call that searches and reads the matching
    /// segments together (`TranscriptStore.searchMatches`), so a transcript saved meanwhile cannot pair
    /// old offsets with new text. A match across segments brings each of them.
    func searchMatches(_ phrase: String, limit: Int) async throws -> [[HandoffPassage]] {
        try await store.searchMatches(phrase, limit: limit).map { match in
            let source = KeeperTranscriptSources.source(of: TranscriptSnapshot(transcript: match.transcript, version: match.version))
            return match.segments.map { Self.passage($0, in: match.transcript, source: source) }
        }
    }

    /// Every passage of one recording, with the snapshot it was read from.
    func passages(ofRecording id: String) async throws -> [HandoffPassage] {
        guard let snapshot = try await store.snapshot(for: id) else { return [] }
        let source = KeeperTranscriptSources.source(of: snapshot)
        return snapshot.transcript.segments.map { Self.passage($0, in: snapshot.transcript, source: source) }
    }

    static func passage(_ segment: TranscriptSegment, in transcript: Transcript, source: TranscriptSource?) -> HandoffPassage {
        HandoffPassage(recordingID: transcript.recordingID, recordingStart: transcript.recordingStart,
                       offset: segment.startOffset, endOffset: segment.endOffset,
                       date: segment.wallClockStart ?? transcript.recordingStart.addingTimeInterval(segment.startOffset),
                       text: segment.text, source: source)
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
    /// What the switches show while writes are under way and after one fails (`PrivateSwitches`).
    private var switches = PrivateSwitches()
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
                let written = switches.changesWritten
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
        switches.loaded(written: written)
        if let marks = loaded.marks {
            self.marks = marks
            // A mark the file now holds no longer needs holding (`PendingPrivateMarks`), unless its
            // switch's latest write had not finished when this read started.
            services?.pendingMarks.settle(with: marks, waiting: switches.waiting)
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
    func isPrivate(day: String, shown: DateInterval?, timeZone: String) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        guard let shown else { return marks.days.contains(day) }
        return switches.isOn(.day(day, shown: shown, timeZone: timeZone), marks: marks)
    }

    /// The zones the day is marked in other than as it is listed now, for the switch's footnote: marks
    /// on the date that are not this listing's own, which its switch never turns off.
    func otherZonesMarked(day: String, shown: DateInterval?, timeZone: String) -> [String] {
        guard let shown, marksLoaded, marksProblem == nil else { return [] }
        let others = marks.dayMarks.filter {
            $0.day == day && !PrivateMarkSet(dayMarks: [$0]).owns(day: day, shown: shown, timeZone: timeZone)
        }
        return Set(others.map { $0.timeZone ?? "every time zone" }).sorted()
    }

    /// Whether a recording's switch shows on: what the owner asked for while that write is under way,
    /// else whether the marks file holds any of its audio (`range`, its positions in the archive now).
    func isPrivate(recording range: RecordingRange?) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        guard let range else { return true }
        return switches.isOn(.recording(range), marks: marks)
    }

    func markProblem(day: String, shown: DateInterval?, timeZone: String) -> String? {
        guard let shown else { return nil }
        return switches.problem(.day(day, shown: shown, timeZone: timeZone))
    }

    /// The failure of any write for this recording's audio, including one made through another switch
    /// before Keeper regrouped the recordings.
    func markProblem(recording range: RecordingRange?) -> String? {
        guard let range else { return nil }
        return switches.problem(.recording(range))
    }

    /// Marks or unmarks a day as it is listed: `shown` is the absolute interval its passages were
    /// grouped by, from the day the screen read, and `timeZone` the zone it was listed in. The mark
    /// covers exactly that interval. A new mark counts for every export at once, before its write
    /// lands, and for the rest of this process if the write fails (`PendingPrivateMarks`). Turning it
    /// off removes this listing's own marks by exact identity, held or saved; a mark made as listed in
    /// another zone stays, even one covering these hours.
    func setPrivate(_ value: Bool, day: String, shown: DateInterval, timeZone: String) {
        let mark = PrivateMarkSet(dayMarks: [PrivateDayMark(day: day, timeZone: timeZone, shown: shown)])
        if !value { services?.pendingMarks.releaseDay(day, shown: shown, timeZone: timeZone) }
        changeMark(.day(day, shown: shown, timeZone: timeZone), value: value, hold: value ? mark : nil) { library in
            try library.setPrivate(value, day: day, shown: shown, timeZone: timeZone)
        }
    }

    /// Marks or unmarks a recording's audio: `range` is its positions in the archive now. Turning it
    /// off removes exactly that audio from every mark, held or saved, so a mark that also covers
    /// another recording, a page shared with a neighbour split mid-page included, keeps that audio.
    /// `sessionEndListing`: the accepted scan whose list showed no later recording of its session.
    /// Turning the switch off also clears an older mark left running to the end of the session from
    /// inside this recording only if that scan is still current when the change is applied, after any
    /// earlier write (`AssistantLibrary.setPrivate(_:range:endingSessionListedBy:archive:)`); otherwise
    /// only this recording's own audio is unmarked.
    func setPrivate(_ value: Bool, recording range: RecordingRange, sessionEndListing: ArchivePageIndex.Scan?) {
        guard let archive = services?.archiveIndex else { return }
        if !value { services?.pendingMarks.subtract(range) }
        changeMark(.recording(range), value: value, hold: value ? PrivateMarkSet(recordingRanges: [range]) : nil) { library in
            try library.setPrivate(value, range: range, endingSessionListedBy: sessionEndListing, archive: archive)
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

    /// Writes a mark change off the main actor, after any mark change still being written, then
    /// reloads. Turning a switch on holds its mark in `PendingPrivateMarks` from now until a read of the
    /// file shows it (or the owner turns it off). A failed write keeps the hold for the rest of this
    /// process, the switch goes back to what the file holds, and its message says the mark was not
    /// saved and is protected only until Keeper closes. Holds are never written anywhere else, so a
    /// full disk cannot fail a second time. Turning a switch off drops its holds at once.
    private func changeMark(_ subject: PrivateSwitches.Subject, value: Bool, hold: PrivateMarkSet?,
                            _ edit: @escaping @Sendable (AssistantLibrary) throws -> Void) {
        guard let services else { return }
        let library = services.library
        let number = switches.request(value, subject)
        if let hold {
            services.pendingMarks.hold(hold, key: subject.key)
        } else {
            services.pendingMarks.release(key: subject.key)
        }
        let previous = lastMarkChange
        lastMarkChange = Task {
            await previous?.value
            let failure = await Self.write(edit, to: library)
            switches.written(number, value, subject, failure: failure)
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
        let composer = services.composer
        // Before the read: any change from here on refuses the text at its last check.
        let readAt = composer.epoch()
        let read = try await selection.read(from: KeeperTranscriptReader(store: store), marks: services.marks,
                                            includeDailyNote: includeDailyNote)
        return try await composer.compose(question: question, passages: read.passages, notes: read.notes, readAt: readAt)
    }

    /// Whether a payload may leave now: composed under the revision that holds now, and none of its
    /// recordings Private under the marks and coverage as they stand now
    /// (`HandoffComposer.isReleasable`).
    func isReleasable(_ payload: HandoffPayload) async -> Bool {
        guard let services else { return false }
        return await services.composer.isReleasable(payload)
    }

    /// The last check before the text goes to the share sheet, synchronous so nothing changes between
    /// it and the hand-over: the privacy epoch has not moved since the text was read, so no transcript
    /// save, mark, hold, archive commit, lock change or scan change came between
    /// (`HandoffComposer.isCurrent`).
    func isCurrent(_ payload: HandoffPayload) -> Bool {
        services?.composer.isCurrent(payload) ?? false
    }

    /// Counts shares refused at the moment an app asked for the text, so the sheet can say so.
    private(set) var shareRefusals = 0

    /// What the share sheet hands the app the owner picked (Copy included), asked for at that moment
    /// (`CheckedShareText`): the payload's text if `isCurrent` holds now; otherwise nil, nothing is
    /// shared, and `shareRefusals` moves so the sheet composes again and tells the owner.
    func releaseForShare(_ payload: HandoffPayload) -> String? {
        // Never while transcript export is off, whatever the payload (`KeeperFeatures.transcriptExport`).
        guard KeeperFeatures.transcriptExport, isCurrent(payload) else {
            shareRefusals += 1
            return nil
        }
        return payload.text
    }
}
