import Foundation
import Observation
import PendantAssistant
import PendantCore
import PendantModels
import PendantTranscripts

/// The one `TranscriptStore` per process. The Today and Recordings tabs, the automatic transcription
/// queue and the Shortcuts actions all share it, because the store must be the only writer of its
/// folder (its own rule) and the Shortcuts actions run in the app's process.
///
/// The store names days in the iPhone's time zone when it is first opened and keeps that zone until
/// Keeper closes, as `TranscriptStore` does on `main`; Shortcuts select days in the same zone
/// (`TranscriptStore.timeZone`). Privacy never depends on this: a day mark stores the absolute
/// interval the owner saw (`PrivateDayMark`), and the check reads no zone.
enum KeeperTranscripts {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var opened: (path: String, store: TranscriptStore)?

    static var directory: URL? {
        (try? SyncJournalStore.defaultDirectory())?.appending(path: "Transcript Library", directoryHint: .isDirectory)
    }

    /// The store for `directory`, opened once. Whoever opens it first, the folder is prepared with
    /// `completeUnlessOpen` protection before the store creates anything in it, as `main`'s media open
    /// did (`prepare`).
    static func store(at directory: URL) throws -> TranscriptStore {
        try lock.withLock { () throws -> TranscriptStore in
            let path = directory.standardizedFileURL.path
            if let opened, opened.path == path { return opened.store }
            // Shortcuts and background readers can reach this before the archive
            // opens. Refuse a partial projection instead of stamping it current.
            let root = directory.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: "Archive")
            guard try RecordingTime.backfillComplete(in: root) else { throw KeeperArchiveError.notIndexed }
            try prepare(directory)
            // Every transcript save advances the privacy epoch at the write itself.
            let store = try TranscriptStore(directory: directory, timeZone: .current,
                                            hasCalendarDate: { transcript in
                guard let source = transcript.sourceRevision, source.start == transcript.recordingStart,
                      let dates = RecordingTime.ReceiptReader(in: root) else { return false }
                var scope: PageScope?
                return TranscriptSource.hasCalendarDate(recordingID: transcript.recordingID, revision: source.revision) { range, page in
                    if scope == nil { scope = try? PageScope(device: range.device, session: range.session, epoch: range.epoch) }
                    guard let scope, let date = dates.trustedDate(scope: scope, index: page) else { return false }
                    // The first page may start before the split recording.
                    return page != range.firstPage ||
                        abs(date.addingTimeInterval(Double(range.start.packet) / 50).timeIntervalSince(source.start)) < 0.001
                }
            }, privacyChanged: { PrivacyEpoch.shared.advance() })
            opened = (path, store)
            return store
        }
    }

    /// The store if the library exists. Never creates the folder: a Shortcut run before Keeper has
    /// transcribed anything finds no transcripts.
    static func existingStore() throws -> TranscriptStore? {
        if let current = lock.withLock({ opened?.store }) { return current }
        guard let directory, FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return try store(at: directory)
    }

    static func previewRoot() throws -> URL {
        try SyncJournalStore.defaultDirectory().resolvingSymlinksInPath().appending(path: "Archive")
    }

    /// A fast owner-only launch must never open through a known fault or an
    /// incomplete archive migration. The store itself remains process-wide.
    static func existingTimelineStore() throws -> TranscriptStore? {
        let reader = try Archive.TranscriptPageReader(in: previewRoot())
        let existing = try existingStore()
        try reader.checkMarkers()
        return existing
    }

    /// The zone the store names days in: the open store's, or the iPhone's, which is the zone it opens
    /// in. Opens nothing.
    static func timeZone() async -> TimeZone {
        guard let store = lock.withLock({ opened?.store }) else { return .current }
        return await store.timeZone
    }

    private static func prepare(_ directory: URL) throws {
        try SyncJournalStore.prepare(directory, policy: IPhoneFilePolicy())
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                              ofItemAtPath: directory.path)
    }
}

/// Existing recordings stay available to local features. Off the phone, a revision alone is
/// insufficient: the saved end must agree with the recording used for recognition (#32).
struct KeeperTranscriptSources: TranscriptSourceReader {
    enum Use: Sendable { case onDevice, export }
    let use: Use

    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        let store = try? KeeperTranscripts.existingStore()
        var result: [String: TranscriptSource] = [:]
        for id in recordingIDs {
            guard let snapshot = try? await store?.snapshot(for: id) else {
                // An absent source ordinarily falls back to the ID alone. That cannot authorize export.
                if use == .export, var missing = TranscriptSource.unknown(id) {
                    missing.untrusted = true
                    result[id] = missing
                }
                continue
            }
            switch use {
            case .export:
                result[id] = Self.source(of: snapshot, id: id)
            case .onDevice:
                let transcript = snapshot.transcript
                result[id] = TranscriptSource.checked(recordingID: id, audio: nil,
                    revision: transcript.sourceRevision?.revision, span: transcript.coveredSpan,
                    version: snapshot.version, untrusted: transcript.recordingID != id)
            }
        }
        return result
    }

    /// Hand-offs and Shortcuts judge the same snapshot they quote, without another lookup.
    static func source(of snapshot: TranscriptSnapshot, id: String) -> TranscriptSource? {
        let transcript = snapshot.transcript
        return TranscriptSource.checked(recordingID: id, audio: nil,
                                        revision: transcript.sourceRevision?.revision, span: transcript.coveredSpan,
                                        version: snapshot.version, untrusted: !transcript.hasVerifiedCoverage(for: id))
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
            sources[id] = KeeperTranscriptSources.source(of: snapshot, id: id)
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
            let source = KeeperTranscriptSources.source(of: TranscriptSnapshot(transcript: match.transcript, version: match.version),
                                                        id: match.recordingID)
            return match.segments.map { Self.passage($0, in: match.transcript, id: match.recordingID, source: source) }
        }
    }

    /// Every passage of one recording, with the snapshot it was read from.
    func passages(ofRecording id: String) async throws -> [HandoffPassage] {
        guard let snapshot = try await store.snapshot(for: id) else { return [] }
        let source = KeeperTranscriptSources.source(of: snapshot, id: id)
        return snapshot.transcript.segments.map { Self.passage($0, in: snapshot.transcript, id: id, source: source) }
    }

    /// A passage labelled with the ID it was read under (`id`), never the ID the saved file names.
    static func passage(_ segment: TranscriptSegment, in transcript: Transcript, id: String,
                        source: TranscriptSource?) -> HandoffPassage {
        HandoffPassage(recordingID: id, recordingStart: transcript.recordingStart,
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
    /// Uses the Private-marks plumbing only (`KeeperPrivacy`), never `AIServices`, so showing Today or
    /// Recordings reads no usage ledger or activity log (round 20).
    static let shared = KeeperAIState(services: KeeperPrivacy.shared)

    private let services: KeeperPrivacy?
    private(set) var marks = PrivateMarkSet()
    private(set) var notes: [AINote] = []
    /// Why the marks could not be read. Until fixed, every recording counts as Private.
    private(set) var marksProblem: String?
    private(set) var notesProblem: String?
    /// What the switches show while writes are under way and after one fails (`PrivateSwitches`).
    private var switches = PrivateSwitches()
    /// Drops the second tap of a double tap on Pause or Resume.
    private var pauseTaps = PauseTaps()
    /// Why the last AI-note deletion failed.
    private(set) var noteChangeProblem: String?
    private(set) var revision = 0
    /// Changes as soon as a Private mark is asked for (once it is held, before it is written) and after every
    /// read of the marks, so Today's conversation cards read before then show their time and duration only
    /// until they are read again (Phase 2b, `TodayCards`).
    private(set) var privacyRevision = 0
    /// Whether the marks have been read and can be judged: until then Today's cards show time and duration only.
    var privacyReadable: Bool { marksLoaded && marksProblem == nil }

    init(services: KeeperPrivacy?) {
        self.services = services
        reload()
    }

    /// Whether the marks have been read once. Until then every day and recording shows as Private and
    /// the switches wait, so a switch is never shown off for a day that is marked.
    private(set) var marksLoaded = false
    /// Whether a read of the marks has succeeded since Keeper opened. A later one that fails, as while locked, changes nothing.
    private var marksRead = false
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
        let wasLoaded = marksLoaded, previousMarks = self.marks, previousProblem = marksProblem
        switches.loaded(written: written)
        if let marks = loaded.marks {
            self.marks = marks
            marksRead = true
            // A mark the file now holds no longer needs holding (`PendingPrivateMarks`), unless its
            // switch's latest write had not finished when this read started.
            services?.pendingMarks.settle(with: marks, waiting: switches.waiting)
        }
        marksProblem = loaded.marksProblem
        if let notes = loaded.notes { self.notes = notes }
        notesProblem = loaded.notesProblem
        marksLoaded = true
        revision += 1
        // Only when what Today's cards are judged by changed: a read of the same marks (every return to the
        // foreground) leaves the cards shown. A mark request moves it in `changeMark`.
        if !wasLoaded || self.marks != previousMarks || marksProblem != previousProblem { privacyRevision += 1 }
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
    /// else whether the marks file holds any of its audio (`range`, its positions in the archive now), or of
    /// the same audio under another Bluetooth ID. A mark there keeps the switch on after it is turned off.
    func isPrivate(recording range: RecordingRange?) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        guard let range else { return true }
        return switches.isOn(.recording(range), marks: marks, same: services?.archiveIndex.sameAudio ?? SameAudio())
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
    /// Nothing else is removed: an older mark left running to the end of the session keeps the part
    /// after this recording, so a later recording stays Private until it is turned off itself
    /// (`AssistantLibrary.setPrivate(_:range:)`).
    func setPrivate(_ value: Bool, recording range: RecordingRange) {
        guard services != nil else { return }
        if !value { services?.pendingMarks.subtract(range) }
        changeMark(.recording(range), value: value, hold: value ? PrivateMarkSet(recordingRanges: [range]) : nil) { library in
            try library.setPrivate(value, range: range)
        }
    }

    // MARK: Pause (PrivatePause.swift)

    /// The pause to show as running, one whose write failed or whose end isn't saved yet included.
    var runningPause: PrivateStretch? {
        guard let services else { return nil }
        return switches.runningPause(marks: marks, pending: services.pendingMarks)
    }

    /// Whether a sync leaves the Pendant's clock alone instead of setting it to `date`: a pause is running and `date` no
    /// longer agrees with its tap, or the marks haven't been read yet, so a pause may be running.
    func leavesPendantClock(settingTo date: Date) -> Bool {
        guard marksRead else { return true }
        return runningPause?.clockMoved(at: PauseReading(date: date, uptime: PauseReading.now().uptime)) ?? false
    }

    /// Whether Resume was tapped and its write is under way.
    var pauseEnding: Bool { switches.isEndingPause }

    /// Finished pauses, newest first.
    var finishedPauses: [PrivateStretch] { switches.finishedPauses(marks: marks) }

    /// Why the last write of Pause or Resume failed.
    var pauseProblem: String? { services.flatMap { switches.pauseProblem(marks: marks, pending: $0.pendingMarks) } }

    /// Whether the running pause is only held, because saving it failed.
    var pauseUnsaved: Bool { pauseProblem != nil && marks.runningPause == nil }

    func removalProblem(_ pause: PrivateStretch) -> String? { switches.problem(.finishedPause(pause)) }

    /// Pauses that keep something in `span` Private, whatever its own switch shows.
    func pauses(covering span: DateInterval?) -> [PrivateStretch] {
        guard let span, let services, privacyReadable else { return [] }
        return services.pendingMarks.effective(marks).pauses(covering: span)
    }

    /// Marks time as Private from now until `resume`. It counts from this tap, before it is written. Nothing happens
    /// while a pause is running, or while the marks can't be read: everything is Private then, and the screen says so.
    func pause() {
        let now = PauseReading.now()
        guard let services, privacyReadable, pauseTaps.accept(at: now),
              let change = switches.pause(at: now, marks: marks, pending: services.pendingMarks) else { return }
        changePause(change)
    }

    /// Ends the running pause. It stays on until the finished one is saved.
    func resume() {
        let now = PauseReading.now()
        guard let services, privacyReadable, pauseTaps.accept(at: now),
              let change = switches.resume(at: now, marks: marks, pending: services.pendingMarks) else { return }
        changePause(change)
    }

    /// Writes again a pause that wasn't saved, from its first tap.
    func savePauseAgain() {
        guard let services, privacyReadable,
              let change = switches.pauseAgain(marks: marks, pending: services.pendingMarks) else { return }
        changePause(change)
    }

    /// Removes a finished pause for good: its time is Private afterwards only if another mark covers it.
    func removePause(_ pause: PrivateStretch) {
        changeMark(.finishedPause(pause), value: false, hold: nil) { library in try library.removePause(pause) }
    }

    private func changePause(_ change: PauseChange) {
        changeMark(.pause, value: change.starts, hold: nil, pause: change) { library in try change.write(to: library) }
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
    /// full disk cannot fail a second time. Turning a switch off drops its holds at once. Turning one on
    /// then removes the conversation cards, the undecided to-do suggestions and the recap and scheduled-prompt
    /// text it makes Private (the hold counts even if the write failed). A pause was asked for and held already
    /// (`PauseChange`), and Resume lets go of it only once its end is saved.
    private func changeMark(_ subject: PrivateSwitches.Subject, value: Bool, hold: PrivateMarkSet?, pause: PauseChange? = nil,
                            _ edit: @escaping @Sendable (AssistantLibrary) throws -> Void) {
        guard let services else { return }
        let library = services.library
        let number = pause?.number ?? switches.request(value, subject)
        if pause != nil {
            // Held by `PrivateSwitches.pause`.
        } else if let hold {
            services.pendingMarks.hold(hold, key: subject.key)
        } else {
            services.pendingMarks.release(key: subject.key)
        }
        privacyRevision += 1
        let previous = lastMarkChange
        lastMarkChange = Task {
            await previous?.value
            let failure = await Self.write(edit, to: library)
            switches.written(number, value, subject, failure: failure)
            if let pause { switches.finish(pause, failure: failure, pending: services.pendingMarks) }
            reload()
            if value { KeeperAutomation.removeConversationCardsNowPrivate() }
            // Phase 4a-1: and the undecided to-do suggestions it makes Private.
            if value { KeeperTodos.removeSuggestionsNowPrivate() }
            // Phase 4b-1: and the recap and scheduled-prompt text drawn from it.
            if value { KeeperRecaps.removeTextNowPrivate() }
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
