import Foundation
import Observation
import PendantAssistant
import PendantModels
import PendantTranscripts

/// The one `TranscriptStore` per process. The Today and Recordings tabs, the automatic transcription
/// queue and the Shortcuts actions all share it, because the store must be the only writer of its
/// folder (its own rule) and the Shortcuts actions run in the app's process.
enum KeeperTranscripts {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var opened: (path: String, store: TranscriptStore)?
    /// The zone the open store names days in, which the screens show. A day is marked Private in this
    /// zone, so the mark covers the hours the owner saw listed under that day.
    nonisolated(unsafe) private static var storeZone: TimeZone?
    nonisolated(unsafe) private static var zoneObserver: (any NSObjectProtocol)?

    static var directory: URL? {
        (try? SyncJournalStore.defaultDirectory())?.appending(path: "Transcript Library", directoryHint: .isDirectory)
    }

    /// The store for `directory`, opened once. `prepare` runs before the first open only.
    static func store(at directory: URL, prepare: () throws -> Void) throws -> TranscriptStore {
        lock.lock()
        defer { lock.unlock() }
        let path = directory.standardizedFileURL.path
        if let opened, opened.path == path {
            // The lock is held here, so compare directly rather than through `followIfZoneChanged`.
            if let storeZone, storeZone.identifier != TimeZone.current.identifier {
                Task { await followCurrentTimeZone() }
            }
            return opened.store
        }
        try prepare()
        let zone = TimeZone.current
        let store = try TranscriptStore(directory: directory, timeZone: zone)
        opened = (path, store)
        storeZone = zone
        if zoneObserver == nil {
            zoneObserver = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: nil) { _ in
                Task { await followCurrentTimeZone() }
            }
        }
        return store
    }

    /// The store if the library exists. Never creates the folder: a Shortcut run before Keeper has
    /// transcribed anything finds no transcripts.
    static func existingStore() throws -> TranscriptStore? {
        let current = lock.withLock { opened?.store }
        if let current {
            followIfZoneChanged()
            return current
        }
        guard let directory, FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return try store(at: directory, prepare: {})
    }

    /// Compares the store's zone with the iPhone's on each access, in case the change notification was
    /// missed, and moves the store if they differ. Callers that select by day also await
    /// `followCurrentTimeZone()` first.
    private static func followIfZoneChanged() {
        let stale = lock.withLock { storeZone.map { $0.identifier != TimeZone.current.identifier } ?? false }
        if stale { Task { await followCurrentTimeZone() } }
    }

    /// The zone days are shown and selected in: the open store's, or the iPhone's before one is open.
    static var displayZone: TimeZone {
        lock.withLock { storeZone ?? .current }
    }

    /// Moves the open store to the iPhone's current zone, if it changed, so the days it lists, the
    /// days Shortcuts select and the zone a new mark records all agree. Called when the system zone
    /// changes and before each hand-off or Shortcuts run.
    static func followCurrentTimeZone() async {
        guard let store = lock.withLock({ opened?.store }) else { return }
        NSTimeZone.resetSystemTimeZone()
        let zone = TimeZone.current
        guard await store.timeZone.identifier != zone.identifier else { return }
        // If the change fails, the store still names days in its old zone; marks and selection follow it.
        try? await store.setTimeZone(zone)
        let current = await store.timeZone
        lock.withLock { storeZone = current }
    }
}

/// Recording spans for the Private marks, from the shared transcript store's saved JSON. They are
/// absolute times, so the store's time zone plays no part. Until the store
/// is open nothing is placed, so while any day is marked every recording counts as Private (§4.3).
struct TranscriptStoreSpans: RecordingSpans {
    func spans(of recordingIDs: Set<String>) async -> [String: DateInterval] {
        guard let store = try? KeeperTranscripts.existingStore() else { return [:] }
        return (try? await store.spans(for: recordingIDs)) ?? [:]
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

/// What a hand-off is about.
enum HandoffSelection: Sendable {
    case day(String)
    case recording(String)
    case search(query: String, hits: [TranscriptSearchHit])

    var title: String {
        switch self {
        case .day(let day): day
        case .recording: "This recording"
        case .search(let query, let hits): "\(hits.count) \(hits.count == 1 ? "result" : "results") for “\(query)”"
        }
    }

    var offersDailyNote: Bool {
        if case .day = self { true } else { false }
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
    var changeProblem: String?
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
    /// Marks have their own queue: a mark never waits behind an AI-notes write (up to 8 MB).
    private var lastMarkChange: Task<Void, Never>?
    /// The last AI-notes change started.
    private var lastNoteChange: Task<Void, Never>?
    /// What the owner last asked for, per day ("d:" + day) or recording ("r:" + ID), and the change
    /// number that asked. The switches show it until a read made after that change has finished, so a
    /// read that started earlier cannot flip a switch back.
    private var requested: [String: (value: Bool, change: Int)] = [:]
    /// Numbers changes as they are made, and counts those whose write has finished.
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
        if let marks = loaded.marks { self.marks = marks }
        marksProblem = loaded.marksProblem
        if let notes = loaded.notes { self.notes = notes }
        notesProblem = loaded.notesProblem
        marksLoaded = true
        revision += 1
    }

    func isPrivate(day: String) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        return requested["d:" + day]?.value ?? marks.days.contains(day)
    }

    func isPrivate(recording id: String) -> Bool {
        if !marksLoaded || marksProblem != nil { return true }
        return requested["r:" + id]?.value ?? marks.recordings.contains(id)
    }

    /// Marks or unmarks a day in the zone the day was listed in (`KeeperTranscripts.displayZone`), so
    /// the mark covers the passages shown under it. A new mark counts for every export at once, before
    /// its write lands (`PendingPrivateMarks`).
    func setPrivate(_ value: Bool, day: String) {
        let zone = KeeperTranscripts.displayZone
        let mark = PrivateMarkSet(dayMarks: [PrivateDayMark(day: day, timeZone: zone.identifier)])
        changeMark(key: "d:" + day, value: value, pending: value ? mark : nil) { try $0.setPrivate(value, day: day, timeZone: zone) }
    }

    func setPrivate(_ value: Bool, recording id: String) {
        let mark = PrivateMarkSet(recordings: [id])
        changeMark(key: "r:" + id, value: value, pending: value ? mark : nil) { try $0.setPrivate(value, recording: id) }
    }

    func deleteNote(_ id: String) {
        guard let library = services?.library else { return }
        let previous = lastNoteChange
        lastNoteChange = Task {
            await previous?.value
            changeProblem = await Self.write({ try $0.deleteAINote(id: id) }, to: library)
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
    /// reloads. A Private mark is held in `PendingPrivateMarks` from now until its write has finished.
    private func changeMark(key: String, value: Bool, pending: PrivateMarkSet?,
                            _ edit: @escaping @Sendable (AssistantLibrary) throws -> Void) {
        guard let services else { return }
        let library = services.library
        changesMade += 1
        let number = changesMade
        requested[key] = (value, number)
        let token = pending.map { services.pendingMarks.begin($0) }
        let previous = lastMarkChange
        lastMarkChange = Task {
            await previous?.value
            changeProblem = await Self.write(edit, to: library)
            // The file and the revision now hold the mark, or the write failed and says so.
            if let token { services.pendingMarks.finish(token) }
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

    /// Composes the text for a hand-off. Every passage goes through the shared source check.
    func compose(_ selection: HandoffSelection, question: String, includeDailyNote: Bool) async throws -> HandoffPayload {
        guard let services else { throw HandoffRefusal.nothingSelected }
        guard let store = try KeeperTranscripts.existingStore() else { throw HandoffRefusal.nothingSelected }
        await KeeperTranscripts.followCurrentTimeZone()
        let reader = KeeperTranscriptReader(store: store)
        let passages: [HandoffPassage]
        var notes: [HandoffNote] = []
        switch selection {
        case .day(let day):
            passages = try await reader.passages(onDay: day)
            if includeDailyNote, let note = try await reader.dailyNote(onDay: day) { notes = [note] }
        case .recording(let id):
            passages = try await reader.passages(ofRecording: id)
        case .search(_, let hits):
            passages = try await reader.passages(for: hits)
        }
        return try await services.composer.compose(question: question, passages: passages, notes: notes)
    }

    /// Whether a payload may leave now: composed under the settings revision that holds now, and none
    /// of its recordings Private under the marks and transcripts as they stand now. A passage
    /// transcribed on a marked day after the text was composed makes its recording Private without
    /// moving the revision, so the sources are checked again (`HandoffComposer.isReleasable`).
    func isReleasable(_ payload: HandoffPayload) async -> Bool {
        guard let services else { return false }
        return await services.composer.isReleasable(payload)
    }
}
