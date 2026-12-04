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

    static var directory: URL? {
        (try? SyncJournalStore.defaultDirectory())?.appending(path: "Transcript Library", directoryHint: .isDirectory)
    }

    /// The store for `directory`, opened once. `prepare` runs before the first open only.
    static func store(at directory: URL, prepare: () throws -> Void) throws -> TranscriptStore {
        lock.lock()
        defer { lock.unlock() }
        let path = directory.standardizedFileURL.path
        if let opened, opened.path == path { return opened.store }
        try prepare()
        let store = try TranscriptStore(directory: directory)
        opened = (path, store)
        return store
    }

    /// The store if the library exists. Never creates the folder: a Shortcut run before Keeper has
    /// transcribed anything finds no transcripts.
    static func existingStore() throws -> TranscriptStore? {
        lock.lock()
        let current = opened?.store
        lock.unlock()
        if let current { return current }
        guard let directory, FileManager.default.fileExists(atPath: directory.path) else { return nil }
        return try store(at: directory, prepare: {})
    }
}

/// Recording spans for the Private marks, from the shared transcript store's saved JSON. They are
/// absolute times, so the store's time zone, fixed when it was opened, plays no part. Until the store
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
        var result: [HandoffPassage] = []
        for passage in detail.passages {
            if transcripts[passage.recordingID] == nil {
                transcripts[passage.recordingID] = try await store.transcript(for: passage.recordingID)
            }
            let transcript = transcripts[passage.recordingID] ?? nil
            let segment = transcript?.segments.first { $0.startOffset == passage.offset }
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
    /// so a passage with several matches is listed once.
    func passages(for hits: [TranscriptSearchHit]) async throws -> [HandoffPassage] {
        var transcripts: [String: Transcript?] = [:]
        var result: [HandoffPassage] = []
        var seen: Set<String> = []
        for hit in hits {
            guard seen.insert("\(hit.offsetSeconds)|\(hit.recordingID)").inserted else { continue }
            if transcripts[hit.recordingID] == nil { transcripts[hit.recordingID] = try await store.transcript(for: hit.recordingID) }
            guard let transcript = transcripts[hit.recordingID] ?? nil,
                  let segment = transcript.segments.first(where: { $0.startOffset == hit.offsetSeconds }) else { continue }
            result.append(Self.passage(segment, in: transcript))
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
    /// The last change started, so changes reach the file in the order the owner made them.
    private var lastChange: Task<Void, Never>?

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
                let loaded = await Self.load(library)
                apply(loaded)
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

    private func apply(_ loaded: Loaded) {
        if let marks = loaded.marks { self.marks = marks }
        marksProblem = loaded.marksProblem
        if let notes = loaded.notes { self.notes = notes }
        notesProblem = loaded.notesProblem
        marksLoaded = true
        revision += 1
    }

    func isPrivate(day: String) -> Bool { !marksLoaded || marksProblem != nil || marks.days.contains(day) }
    func isPrivate(recording id: String) -> Bool { !marksLoaded || marksProblem != nil || marks.recordings.contains(id) }

    func setPrivate(_ value: Bool, day: String) {
        let zone = TimeZone.current
        change { try $0.setPrivate(value, day: day, timeZone: zone) }
    }

    func setPrivate(_ value: Bool, recording id: String) {
        change { try $0.setPrivate(value, recording: id) }
    }

    func deleteNote(_ id: String) {
        change { try $0.deleteAINote(id: id) }
    }

    func notes(on day: String) -> [AINote] { notes.filter { $0.day == day } }

    /// Days with AI notes matching a phrase, or every such day for an empty phrase.
    nonisolated static func noteDays(_ phrase: String) async -> [String] {
        let notes = await MainActor.run { shared.notes }
        return phrase.isEmpty ? Array(Set(notes.map(\.day))) : AINoteRules.days(matching: phrase, in: notes)
    }

    /// Writes a change off the main actor, after any change still being written, then reloads.
    private func change(_ edit: @escaping @Sendable (AssistantLibrary) throws -> Void) {
        guard let library = services?.library else { return }
        let previous = lastChange
        lastChange = Task {
            await previous?.value
            changeProblem = await Self.write(edit, to: library)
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
