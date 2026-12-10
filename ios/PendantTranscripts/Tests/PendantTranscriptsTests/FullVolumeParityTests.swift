import CryptoKit
import Foundation
@testable import PendantTranscripts
import Testing

// Issue #37: the same writes on a real, small volume that runs out of space, compared with `main`'s
// store. CI creates the volume and names it in PENDANT_TRANSCRIPTS_SMALL_VOLUME (see
// .github/workflows/transcripts-macos.yml); without it these tests are skipped. Synthetic data only.

/// `main`'s transcript store at ee78fbb, reduced to its writes, day read and search, for comparison only.
/// It writes `main`'s files in `main`'s order, deleting the index before a rebuild; only the SQLite
/// statements (`TranscriptIndex`) are shared with today's store.
final class MainReferenceStore {
    private let records: URL
    private let markdown: URL
    private let summaries: URL
    private let database: URL
    private let projectionStamp: URL
    private let stampContents: Data
    private let dayFormat: DateFormatter
    private let timeFormat: DateFormatter
    private let timeZone: TimeZone

    init(directory: URL, timeZone: TimeZone) throws {
        records = directory.appending(path: "recordings", directoryHint: .isDirectory)
        markdown = directory.appending(path: "transcripts", directoryHint: .isDirectory)
        summaries = directory.appending(path: "summaries", directoryHint: .isDirectory)
        database = directory.appending(path: "transcript-search.sqlite3")
        projectionStamp = directory.appending(path: ".transcript-projections")
        stampContents = Data(("3 " + timeZone.identifier).utf8)
        dayFormat = Self.formatter("yyyy-MM-dd", timeZone: timeZone)
        timeFormat = Self.formatter("HH:mm:ss", timeZone: timeZone)
        self.timeZone = timeZone
        try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: markdown, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: summaries, withIntermediateDirectories: true)
    }

    func save(_ transcript: Transcript) throws {
        let data = try JSONEncoder().encode(transcript)
        try ensureProjections()
        let index = try TranscriptIndex(url: database)
        let oldDays = try index.days(for: transcript.recordingID)
        let newDays = days(in: transcript)
        try removeIfExists(projectionStamp)
        try data.write(to: recordFile(transcript.recordingID), options: .atomic)
        try index.beginUpdates()
        try index.update(transcript, days: newDays)
        try index.commitUpdates()
        for day in oldDays.union(newDays) {
            try writeMarkdown(for: day, using: index)
        }
        try stampContents.write(to: projectionStamp, options: .atomic)
    }

    func saveSummary(_ summary: DailySummary, day: String) throws {
        let current = try transcriptDay(day)
        guard !current.passages.isEmpty else { throw CocoaError(.coderInvalidValue) }
        try removeIfExists(projectionStamp)
        let saved = SavedDailySummary(fingerprint: current.fingerprint, summary: summary)
        try JSONEncoder().encode(saved).write(to: summaryFile(day), options: .atomic)
        let index = try TranscriptIndex(url: database)
        try writeMarkdown(for: day, using: index)
        try stampContents.write(to: projectionStamp, options: .atomic)
    }

    func rebuild() throws {
        try removeIfExists(projectionStamp)
        try removeIfExists(database)
        for suffix in ["-journal", "-wal", "-shm"] {
            try removeIfExists(database.deletingLastPathComponent().appending(path: database.lastPathComponent + suffix))
        }
        let index = try TranscriptIndex(url: database)
        try index.createSchema()
        var allDays: Set<String> = []
        let files = try FileManager.default.contentsOfDirectory(at: records, includingPropertiesForKeys: nil)
        try index.beginUpdates()
        for url in files where url.pathExtension == "json" {
            let transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: url))
            let days = days(in: transcript)
            try index.update(transcript, days: days)
            allDays.formUnion(days)
        }
        try index.commitUpdates()
        for day in allDays {
            try writeMarkdown(for: day, using: index)
        }
        let exports = try FileManager.default.contentsOfDirectory(at: markdown, includingPropertiesForKeys: nil)
        for url in exports where url.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.md/) != nil {
            if !allDays.contains(url.deletingPathExtension().lastPathComponent) {
                try removeIfExists(url)
            }
        }
        try stampContents.write(to: projectionStamp, options: .atomic)
    }

    func search(_ phrase: String) throws -> [TranscriptSearchHit] {
        try ensureProjections()
        return try TranscriptIndex(url: database).search(phrase, limit: 50)
    }

    func transcriptDay(_ day: String) throws -> TranscriptDay {
        try ensureProjections()
        return try read(day, using: TranscriptIndex(url: database))
    }

    private func ensureProjections() throws {
        if (try? Data(contentsOf: projectionStamp)) != stampContents
            || !FileManager.default.fileExists(atPath: database.path) {
            try rebuild()
        }
    }

    private func removeIfExists(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func recordFile(_ recordingID: String) -> URL {
        let name = SHA256.hash(data: Data(recordingID.utf8)).map { String(format: "%02x", $0) }.joined()
        return records.appending(path: name + ".json")
    }

    private func summaryFile(_ day: String) -> URL { summaries.appending(path: day + ".json") }

    private func days(in transcript: Transcript) -> Set<String> {
        let dates = transcript.segments.compactMap { segment in
            segment.text.contains(where: { !$0.isWhitespace }) ? transcript.startDate(for: segment) : nil
        }
        return Set(dates.map { dayFormat.string(from: $0) })
    }

    private func read(_ day: String, using index: TranscriptIndex) throws -> TranscriptDay {
        var passages: [DailyPassage] = []
        for id in try index.recordings(for: day) {
            let transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: recordFile(id)))
            for segment in transcript.segments {
                let date = transcript.startDate(for: segment)
                let text = segment.text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if dayFormat.string(from: date) == day, !text.isEmpty {
                    passages.append(DailyPassage(recordingID: id, offset: segment.startOffset, date: date, text: text))
                }
            }
        }
        passages.sort { ($0.date, $0.recordingID, $0.offset, $0.text) < ($1.date, $1.recordingID, $1.offset, $1.text) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fingerprint = Data(SHA256.hash(data: try encoder.encode(passages))).base64EncodedString()
        let saved: SavedDailySummary?
        do {
            saved = try JSONDecoder().decode(SavedDailySummary.self, from: Data(contentsOf: summaryFile(day)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { saved = nil }
        return TranscriptDay(day: day, passages: passages, summary: saved?.fingerprint == fingerprint ? saved?.summary : nil,
                             fingerprint: fingerprint, shown: TranscriptStore.interval(of: day, in: timeZone),
                             timeZoneIdentifier: timeZone.identifier)
    }

    private func writeMarkdown(for day: String, using index: TranscriptIndex) throws {
        let destination = markdown.appending(path: day + ".md")
        let current = try read(day, using: index)
        try index.replaceSummary(current.summary, for: day)
        if current.summary == nil { try removeIfExists(summaryFile(day)) }
        guard !current.passages.isEmpty else {
            try removeIfExists(destination)
            return
        }
        var document = "# \(day)\n"
        if let summary = current.summary {
            document += "\n## Summary\n\n_\(summary.engine.rawValue)_\n\n\(summary.text)\n\n## Passages\n"
        }
        for paragraph in current.passages {
            document += "\n**\(timeFormat.string(from: paragraph.date))** \(paragraph.text)\n"
        }
        try Data(document.utf8).write(to: destination, options: .atomic)
    }

    private static func formatter(_ pattern: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter
    }
}

/// `main`'s seed: the same library as `seedLibrary`, written by `main`'s store.
func seedMainReference(_ library: URL) throws {
    let store = try MainReferenceStore(directory: library, timeZone: .gmt)
    try store.save(faultWords("alpha", "Amber lantern synthetic words.", at: faultDate("2026-12-01T12:00:00Z")))
    try store.save(faultWords("bravo", "Cobalt harbor synthetic words.", at: faultDate("2026-12-02T12:00:00Z")))
    try store.save(faultWords("ghost", "Ghostly orchard synthetic words.", at: faultDate("2026-12-03T12:00:00Z")))
    try store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic amber summary."), day: faultDay1)
    try FileManager.default.removeItem(at: recordFile(library, "ghost"))
}

func performOnMain(_ operation: StoreOperation, on store: MainReferenceStore) throws {
    switch operation {
    case .saveNew:
        try store.save(faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z")))
    case .saveReplacement:
        try store.save(faultWords("alpha", "Bright copper synthetic words.", at: faultDate("2026-12-02T15:00:00Z")))
    case .saveSummary:
        try store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic cobalt summary."), day: faultDay2)
    case .rebuild:
        try store.rebuild()
    default:
        Issue.record("Not compared with main: \(operation.rawValue)")
    }
}

/// The words committed before the operation: alpha's (old or replaced), bravo's and ghost's.
let baselinePhrases = ["amber lantern", "bright copper", "cobalt harbor", "ghostly orchard"]

let smallVolume = ProcessInfo.processInfo.environment["PENDANT_TRANSCRIPTS_SMALL_VOLUME"]

/// Remove the filler files, so a failed case never leaves the next one without space.
func emptyVolume(_ volume: URL) {
    try? FileManager.default.removeItem(at: volume.appending(path: "filler.bin"))
    try? FileManager.default.removeItem(at: volume.appending(path: "reserve.bin"))
}

/// Fill the volume, leaving about `slack` bytes free. Returns the filler to remove.
func fillVolume(_ volume: URL, leaving slack: Int) throws -> URL {
    let reserve = volume.appending(path: "reserve.bin")
    if slack > 0 { try Data(count: slack).write(to: reserve) }
    let filler = volume.appending(path: "filler.bin")
    guard FileManager.default.createFile(atPath: filler.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    let handle = try FileHandle(forWritingTo: filler)
    defer { try? handle.close() }
    var written = 0
    for size in [1 << 20, 1 << 16, 1 << 12, 512] {
        let chunk = Data(count: size)
        while written < 256 << 20, (try? handle.write(contentsOf: chunk)) != nil { written += size }
    }
    try? handle.synchronize()
    try? FileManager.default.removeItem(at: reserve)
    return filler
}

/// For each amount of free space, run the operation on `main`'s store and on today's, each on its own
/// copy of the same library. Today's store keeps search working while the disk is full; after space is
/// freed and the store relaunched it finds every committed word, and every word `main` still finds. The
/// cases share one volume, so they run one at a time.
@Test(.serialized, .enabled(if: smallVolume != nil), arguments: [StoreOperation.saveNew, .saveReplacement, .saveSummary, .rebuild])
func aRealFullDiskNeverLosesWordsMainKeeps(_ operation: StoreOperation) async throws {
    let volume = URL(fileURLWithPath: try #require(smallVolume), isDirectory: true)
    var mainLostWords = false
    emptyVolume(volume)
    for slack in [0, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536, 131_072, 262_144] {
        let label: Comment = "\(operation.rawValue) with \(slack) bytes free"
        defer { emptyVolume(volume) }
        /// Names the phase that throws, with the volume's free space.
        func phase<T>(_ name: String, _ body: () async throws -> T) async throws -> T {
            do {
                return try await body()
            } catch {
                let free = TranscriptStore.availableSpace(at: volume)
                Issue.record("\(label), \(name) threw with \(free.map { String($0) } ?? "?") bytes free: \(error)")
                throw error
            }
        }

        let mainLibrary = volume.appending(path: "main-\(operation.rawValue)-\(slack)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: mainLibrary) }
        try await phase("main seed") { try seedMainReference(mainLibrary) }
        var filler = try await phase("main fill") { try fillVolume(volume, leaving: slack) }
        try? performOnMain(operation, on: MainReferenceStore(directory: mainLibrary, timeZone: .gmt))
        try FileManager.default.removeItem(at: filler)
        let mainAfter = try MainReferenceStore(directory: mainLibrary, timeZone: .gmt)
        var mainFound: Set<String> = []
        for phrase in baselinePhrases {
            if let hits = try? mainAfter.search(phrase), !hits.isEmpty { mainFound.insert(phrase) }
        }
        if !mainFound.contains("ghostly orchard") { mainLostWords = true }

        let library = volume.appending(path: "redo-\(operation.rawValue)-\(slack)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: library) }
        try await phase("seed") { try await seedLibrary(library) }
        filler = try await phase("fill") { try fillVolume(volume, leaving: slack) }
        let store = try TranscriptStore(directory: library, timeZone: .gmt)
        var succeeded = true
        do { try await performOperation(operation, on: store) } catch { succeeded = false }
        // With no space at all the write really fails, so this test exercises a real full disk.
        if slack == 0 { #expect(!succeeded, "\(label): the operation succeeded on a full volume") }
        // While the disk is still full, search finds every committed word.
        try await phase("search while full") { try await expectCommittedWords(operation, in: store, succeeded: false, label) }
        try FileManager.default.removeItem(at: filler)
        try expectOnlyStoreFiles(in: library, label)
        let relaunched = try TranscriptStore(directory: library, timeZone: .gmt)
        var redoFound: Set<String> = []
        try await phase("search after relaunch") {
            for phrase in baselinePhrases {
                if try await isFound(phrase, in: relaunched) { redoFound.insert(phrase) }
            }
        }
        #expect(mainFound.isSubset(of: redoFound), "\(label): main found \(mainFound), the redo found \(redoFound)")
        try await phase("recovery") { try await expectRecovered(operation, at: library, succeeded: succeeded, label) }

        // The room check refuses a rebuild on a nearly full volume before it writes anything. With it off,
        // the disk really fills partway through the rebuild: it removes its partial index, waits for space,
        // and keeps every committed word.
        guard operation == .rebuild else { continue }
        let unchecked = volume.appending(path: "unchecked-\(slack)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: unchecked) }
        try await phase("unchecked seed") { try await seedLibrary(unchecked) }
        filler = try await phase("unchecked fill") { try fillVolume(volume, leaving: slack) }
        let full = try TranscriptStore(directory: unchecked, timeZone: .gmt)
        await full.setChecksRoomBeforeRebuild(false)
        var failure: (any Error)?
        do { try await full.rebuild() } catch { failure = error }
        if slack == 0 { #expect(failure != nil, "\(label): the unchecked rebuild succeeded on a full volume") }
        if let failure {
            #expect(TranscriptStore.isOutOfSpace(failure), "\(label): the unchecked rebuild failed with \(failure)")
            #expect(await full.isWaitingForSpace(), "\(label): no wait after \(failure)")
            #expect(!FileManager.default.fileExists(atPath: unchecked.appending(path: "transcript-search.sqlite3.rebuild").path),
                    "\(label): the partial index was left")
        }
        try await phase("unchecked search while full") {
            try await expectCommittedWords(operation, in: full, succeeded: false, label)
        }
        try FileManager.default.removeItem(at: filler)
        try expectOnlyStoreFiles(in: unchecked, label)
        try await phase("unchecked recovery") {
            try await expectRecovered(operation, at: unchecked, succeeded: failure == nil, label)
        }
    }
    // `main` drops the words that exist only in its index whenever it rebuilds.
    if operation == .rebuild { #expect(mainLostWords) }
}

/// Without a small volume: `main` drops words that exist only in its index at its next rebuild, and a
/// rebuild that fails for space leaves it with no index; today's store keeps both.
@Test func mainLosesWordsTheRedoKeeps() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let mainLibrary = root.appending(path: "main", directoryHint: .isDirectory)
    try seedMainReference(mainLibrary)
    let main = try MainReferenceStore(directory: mainLibrary, timeZone: .gmt)
    #expect(try !main.search("ghostly orchard").isEmpty)
    try main.rebuild()
    #expect(try main.search("ghostly orchard").isEmpty)

    let library = root.appending(path: "redo", directoryHint: .isDirectory)
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    #expect(try await isFound("ghostly orchard", in: store))
    // A rebuild that fails for space keeps the index in place.
    await store.setCheckpoint { step in if step == "rebuild.staging.commit" { throw POSIXError(.ENOSPC) } }
    await #expect(throws: POSIXError.self) { try await store.rebuild() }
    #expect(try await isFound("ghostly orchard", in: store))
    #expect(try await isFound("amber lantern", in: store))
    #expect(try await store.transcriptDay(faultDay1).passages.map(\.text) == ["Amber lantern synthetic words."])
}
