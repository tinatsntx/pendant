import CryptoKit
import Foundation
@testable import PendantTranscripts
import Testing

// Phase 3a: Ask's passage index (docs/keeper-ai-design.md §5.2, §7 row 3a). Synthetic data only.

private func stamp(_ library: URL) -> String? {
    (try? Data(contentsOf: library.appending(path: ".transcript-projections"))).map { String(decoding: $0, as: UTF8.self) }
}

private func segments(_ texts: [String], every seconds: TimeInterval = 10, from start: TimeInterval = 0) -> [TranscriptSegment] {
    texts.enumerated().map { index, text in
        TranscriptSegment(startOffset: start + Double(index) * seconds, endOffset: start + Double(index) * seconds + seconds - 1,
                          text: text)
    }
}

private func transcript(_ id: String, at start: String, _ texts: [String], every seconds: TimeInterval = 10,
                        locale: String = "en_US") -> Transcript {
    Transcript(recordingID: id, recordingStart: faultDate(start), segments: segments(texts, every: seconds),
               engine: .speechAnalyzer, localeIdentifier: locale)
}

/// `seedLibrary`, rebuilt so "ghost" is carried over, then turned into the index phase 0 (#37) left:
/// no passage tables and stamp 4.
private func seedPhaseZeroLibrary(_ library: URL) async throws {
    try await seedLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.rebuild()
    try #require(try await store.carriedOverRecordings() == ["ghost"])
    let db = try SQLiteDatabase(url: library.appending(path: "transcript-search.sqlite3"), create: false)
    try db.execute("DROP TABLE passage_fts")
    try db.execute("DROP TABLE passages")
    try db.execute("DROP TABLE passage_sources")
    // `main`'s index never sets the passage marker (review round 1, F2).
    try db.execute("PRAGMA user_version = 0")
    try Data("4 GMT".utf8).write(to: library.appending(path: ".transcript-projections"))
}

// MARK: The stamp bump and words that exist only in the old index

/// Exit criterion: the stamp bump creates the passage tables, and an index written by `main` (stamp 3)
/// with words only in that index keeps them searchable by phrase. The rebuild that adds the passages is
/// phase 0's rebuild, which carries those words over (`carried_over`); they get no passages, since there
/// is no transcript to cite them from.
@Test func theStampBumpFromThreeAddsPassagesAndKeepsIndexOnlyWords() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedMainLibrary(library)
    #expect(stamp(library) == "3 GMT")
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(stamp(library) == "5 GMT")
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    #expect(try TranscriptIndex(url: library.appending(path: "transcript-search.sqlite3"), create: false).hasPassageTables())
    #expect(try await store.passageRecordingIDs() == ["alpha", "bravo"])
    let amber = try await store.passages(matchingAny: ["amber"])
    #expect(amber.complete)
    #expect(amber.passages.map(\.recordingID) == ["alpha"])
    try await expectPassagesMatchJSON(library, in: store, requireComplete: true, exact: true, "stamp 3")
    // Relaunched, still there, with no further rebuild.
    let reopened = try TranscriptStore(directory: library, timeZone: .gmt)
    #expect(try await reopened.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await reopened.passages(matchingAny: ["cobalt"]).passages.map(\.recordingID) == ["bravo"])
    #expect(await reopened.rebuildAttempts == 0)
}

/// The index phase 0 writes (stamp 4, carried-over words, no passages) upgrades the same way: the
/// carried-over words stay found by phrase search and stay carried over.
@Test func theStampBumpFromFourKeepsCarriedOverWords() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedPhaseZeroLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(stamp(library) == "5 GMT")
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    try await expectPassagesMatchJSON(library, in: store, requireComplete: true, exact: true, "stamp 4")
    #expect(try await store.passages(matchingAny: ["ghostly"]).passages.isEmpty)
}

/// With no room to rebuild, the phase 0 index keeps serving phrase search, passage reads say they may be
/// incomplete, and a save still works: it adds the passage tables in its own transaction and leaves the
/// stamp absent. Once there is room, the rebuild fills every passage and keeps the carried-over words.
@Test func aPhaseZeroIndexKeepsWorkingUntilTheUpgradeCanRebuild() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedPhaseZeroLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    await store.setFreeSpace { 1_024 }
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await store.search("amber lantern").map(\.recordingID) == ["alpha"])
    let before = try await store.passages(matchingAny: ["amber"])
    #expect(!before.complete)
    #expect(before.passages.isEmpty)
    try await store.save(faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z")))
    #expect(stamp(library) == nil)
    let partial = try await store.passages(matchingAny: ["dusky"])
    #expect(!partial.complete)
    #expect(partial.passages.map(\.recordingID) == ["delta"])
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])

    await store.setFreeSpace { nil }
    try await store.rebuild()
    #expect(stamp(library) == "5 GMT")
    #expect(try await store.search("ghostly orchard").map(\.recordingID) == ["ghost"])
    #expect(try await store.carriedOverRecordings() == ["ghost"])
    try await expectPassagesMatchJSON(library, in: store, requireComplete: true, exact: true, "after the deferred upgrade")
}

/// Review F2: a save into a pre-3a index adds the passage tables, nearly empty. That must not make the
/// next rebuild's room check ask for only the old index's size: with room for 1.5 times it plus the
/// reserve, the rebuild is still refused before it writes anything, and charging does not wait.
@Test func aFallbackSaveKeepsTheUpgradeRoomCheck() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    try await seedPhaseZeroLibrary(library)
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let space = await stubbedSpace(store, 1_024)
    #expect(try await isFound("amber lantern", in: store))
    try await store.save(faultWords("delta", "Dusky meadow synthetic words.", at: faultDate("2026-12-04T12:00:00Z")))
    #expect(try TranscriptIndex(url: library.appending(path: "transcript-search.sqlite3"), create: false).hasPassageTables(),
            "the fallback save did not add the passage tables")
    space.value = try indexSize(library) * 3 / 2 + TranscriptStore.rebuildReserve
    let steps = FaultPlan(target: nil, fault: .fullDisk, library: library, killedCopy: library.appending(path: "unused"))
    await store.setCheckpoint { try steps.check($0) }
    await #expect(throws: CocoaError.self) { try await store.rebuild() }
    #expect(!steps.steps.contains("rebuild.staging.write"), "the rebuild started: \(steps.steps)")
    #expect(await !store.isWaitingForSpace())
    #expect(!FileManager.default.fileExists(atPath: library.appending(path: "transcript-search.sqlite3.rebuild").path))
    #expect(try await isFound("ghostly orchard", in: store))
}

// MARK: Passage rows follow the JSON

/// Re-transcription and a recording that grew replace the recording's passages: offsets, days and words
/// are the new transcript's, and the old words are not found.
@Test func reTranscriptionAndGrowthReplaceThePassages() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(transcript("rec", at: "2026-11-10T09:00:00Z", ["Synthetic quartz opening.", "Synthetic quartz middle."]))
    #expect(try await store.passages(ofRecording: "rec", ordinals: 0...10).passages.map(\.startOffset) == [0, 10])

    // The recording grew: more audio, the same start, offsets shifted by a better transcription.
    try await store.save(transcript("rec", at: "2026-11-10T09:00:00Z",
                                    ["Synthetic topaz opening.", "Synthetic topaz middle.", "Synthetic topaz ending."], every: 12))
    let grown = try await store.passages(ofRecording: "rec", ordinals: 0...10)
    #expect(grown.complete)
    #expect(grown.passages.map(\.startOffset) == [0, 12, 24])
    #expect(grown.passages.map(\.endOffset) == [11, 23, 35])
    #expect(grown.passages.map(\.ordinal) == [0, 1, 2])
    #expect(try await store.passages(matchingAny: ["quartz"]).passages.isEmpty)
    #expect(try await store.passages(matchingAny: ["topaz"]).passages.count == 3)

    // Re-transcribed shorter, with a blank segment: blanks get no passage, ordinals stay contiguous.
    try await store.save(transcript("rec", at: "2026-11-10T09:00:00Z", ["Synthetic onyx words.", "   ", "Synthetic onyx close."]))
    let shorter = try await store.passages(ofRecording: "rec", ordinals: 0...10).passages
    #expect(shorter.map(\.ordinal) == [0, 1])
    #expect(shorter.map(\.startOffset) == [0, 20])
    #expect(try await store.passages(matchingAny: ["topaz"]).passages.isEmpty)
    try await expectPassagesMatchJSON(library, in: store, requireComplete: true, exact: true, "replaced")
    try await store.rebuild()
    try await expectPassagesMatchJSON(library, in: store, requireComplete: true, exact: true, "rebuilt")
}

/// A passage's day is the day it starts on in the store's zone, by Today's rule, and a recording that
/// runs past midnight has passages on both days.
@Test func passageDaysFollowTodaysRule() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let chicago = try #require(TimeZone(identifier: "America/Chicago"))
    let store = try TranscriptStore(directory: library, timeZone: chicago)
    // 23:59:40 in Chicago on Nov 10, passages every 10 seconds.
    try await store.save(transcript("late", at: "2026-11-11T05:59:40Z", ["Synthetic ember one.", "Synthetic ember two.",
                                                                        "Synthetic ember three."]))
    let passages = try await store.passages(ofRecording: "late", ordinals: 0...10).passages
    #expect(passages.map(\.day) == ["2026-11-10", "2026-11-10", "2026-11-11"])
    for day in ["2026-11-10", "2026-11-11"] {
        let today = try await store.transcriptDay(day).passages
        #expect(today.map(\.text) == passages.filter { $0.day == day }.map(\.text))
        #expect(today.map(\.offset) == passages.filter { $0.day == day }.map(\.startOffset))
        #expect(today.map(\.date) == passages.filter { $0.day == day }.map(\.date))
    }
    #expect(try await store.passages(matchingAny: ["ember"], days: "2026-11-11"..."2026-11-11").passages.map(\.ordinal) == [2])
}

// MARK: Queries

/// Question words are ORed and ranked with bm25: a passage holding more of them comes first, a passage
/// holding any one of them is found, and the day range is inclusive.
@Test func passageSearchORsWordsAndScopesByDay() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(transcript("a", at: "2026-11-01T10:00:00Z", ["The synthetic lease renewal is for one year.",
                                                                     "Weather talk about synthetic clouds."]))
    try await store.save(transcript("b", at: "2026-11-05T10:00:00Z", ["The landlord sent a synthetic repair list.",
                                                                     "Nothing relevant here at all."]))
    try await store.save(transcript("c", at: "2026-11-20T10:00:00Z", ["Another lease question came up."]))
    let all = try await store.passages(matchingAny: ["lease", "renewal", "landlord"])
    #expect(all.complete)
    #expect(all.passages.first?.recordingID == "a")
    #expect(Set(all.passages.map(\.recordingID)) == ["a", "b", "c"])
    #expect(Set(all.passages.map(\.day)) == ["2026-11-01", "2026-11-05", "2026-11-20"])
    let scoped = try await store.passages(matchingAny: ["lease", "landlord"], days: "2026-11-01"..."2026-11-05")
    #expect(Set(scoped.passages.map(\.day)) == ["2026-11-01", "2026-11-05"])
    #expect(try await store.passages(matchingAny: ["lease"], days: "2026-11-02"..."2026-11-19").passages.isEmpty)
    #expect(try await store.passages(matchingAny: ["lease"], limit: 1).passages.count == 1)
    // Words that are FTS5 syntax are only words.
    #expect(try await store.passages(matchingAny: ["NOT", "OR", "\"", "*", "lease AND"]).passages.isEmpty)
    #expect(try await store.passages(matchingAny: []).passages.isEmpty)
}

/// English and Spanish both match regardless of case and accents (`remove_diacritics 2`), and a name is
/// matched as consecutive words.
/// Review round 1, F4 follow-up (Codex r4882596147): neighbouring pairs that only look like a split
/// name ("Maria" in the first passage but not at its end, "Lopez" in the next but not at its start) rank
/// above a real split, more of them than the limit and than one page of candidates. The real mention is
/// still found, and the read is complete.
@Test func falseSplitCandidatesDoNotHideARealSplitName() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let lookalikes = (0..<550).flatMap { _ in ["Maria went home early.", "Then Lopez called."] }
    try await store.save(transcript("lookalike", at: "2026-11-20T10:00:00Z", lookalikes, every: 2))
    try await store.save(transcript("real", at: "2026-11-10T10:00:00Z", ["We met synthetic Maria", "Lopez at the harbor."]))
    for limit in [1, 3] {
        let found = try await store.mentions(of: "Maria Lopez", limit: limit)
        #expect(found.mentions.map { $0.passages.map(\.recordingID) } == [["real", "real"]], "limit \(limit)")
        #expect(found.mentions.first?.passages.map(\.ordinal) == [0, 1])
        #expect(found.complete)
    }
}

/// Review round 2, F-b: a passage row damaged at rest (an offset that does not read back, or an
/// infinite span) is left out, and the read says it is not complete rather than looking like the end
/// of the matches.
@Test func aDamagedPassageRowMakesTheReadIncomplete() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(transcript("d", at: "2026-11-12T10:00:00Z", ["Synthetic cobalt one.", "Synthetic cobalt two."]))
    let before = try await store.passages(matchingAny: ["cobalt"])
    #expect(before.complete && before.passages.count == 2)
    let db = try SQLiteDatabase(url: library.appending(path: "transcript-search.sqlite3"), create: false)
    try db.execute("UPDATE passages SET start_offset = 'damaged' WHERE ordinal = 0")
    let damaged = try await store.passages(matchingAny: ["cobalt"])
    #expect(damaged.passages.map(\.ordinal) == [1])
    #expect(!damaged.complete)
    try db.execute("UPDATE passage_sources SET span_end = 'inf'")
    let infinite = try await store.passages(matchingAny: ["cobalt"])
    #expect(infinite.passages.isEmpty && !infinite.complete)
    // Review round 3: finite ends whose length overflows to infinity are damaged too.
    try db.execute("UPDATE passage_sources SET span_start = '-1e308', span_end = '1e308'")
    // Only counts are compared, so a failure never prints a date this far out.
    let overflowing = try await store.passages(matchingAny: ["cobalt"])
    let overflowingCount = overflowing.passages.count
    let overflowingComplete = overflowing.complete
    #expect(overflowingCount == 0 && !overflowingComplete)
}

/// Review round 3, H2: over the real store, `indexGeneration` moves on with a save, a summary and a
/// rebuild's swap, not with reads, and passage and mention reads carry it.
@Test func theIndexGenerationMovesWithEveryCommittedChange() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let start = await store.indexGeneration
    try await store.save(transcript("g", at: "2026-11-12T10:00:00Z", ["Synthetic cobalt with Maria Lopez."]))
    let saved = await store.indexGeneration
    #expect(saved > start)
    #expect(try await store.passages(matchingAny: ["cobalt"]).generation == saved)
    let mentions = try await store.mentions(of: "Maria Lopez")
    #expect(mentions.mentions.count == 1 && mentions.generation == saved)
    #expect(await store.indexGeneration == saved)

    let day = try #require(try await store.daysNeedingSummary().first)
    try #require(try await store.saveSummary(DailySummary(engine: .extractive, text: "Synthetic summary."),
                                             for: store.transcriptDay(day)))
    let summarized = await store.indexGeneration
    #expect(summarized > saved)
    #expect(try await store.passages(matchingAny: ["cobalt"]).generation == summarized)

    try await store.rebuild()
    let rebuilt = await store.indexGeneration
    #expect(rebuilt > summarized)
    #expect(try await store.mentions(of: "Maria Lopez").generation == rebuilt)
    #expect(try await store.passages(matchingAny: ["cobalt"]).generation == rebuilt)
    #expect(await store.indexGeneration == rebuilt)
}

@Test func spanishAndEnglishMatchWithoutCaseOrAccents() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(transcript("es", at: "2026-11-03T10:00:00Z",
                                    ["Mañana revisamos el contrato con MARÍA López.", "El niño pidió café sintético."],
                                    locale: "es_ES"))
    try await store.save(transcript("en", at: "2026-11-04T10:00:00Z", ["Maria Lopez called about the synthetic invoice."]))
    #expect(try await store.passages(matchingAny: ["manana"]).passages.map(\.recordingID) == ["es"])
    #expect(try await store.passages(matchingAny: ["mañana"]).passages.map(\.recordingID) == ["es"])
    #expect(try await store.passages(matchingAny: ["nino", "cafe"]).passages.map(\.ordinal) == [1])
    #expect(Set(try await store.passages(mentioning: "maria lopez").passages.map(\.recordingID)) == ["es", "en"])
    #expect(try await store.passages(mentioning: "lopez maria").passages.isEmpty)
    #expect(try await store.passages(mentioning: "María", days: "2026-11-04"..."2026-11-04").passages.map(\.recordingID) == ["en"])
}

/// Each passage carries its offsets, start, day, the recording's source revision and a hash of its
/// recording, offsets and words, which changes when any of them does.
@Test func passagesCarryRevisionAndHash() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let revision = RecordingRevision(start: faultDate("2026-11-06T10:00:00Z"), duration: 30, revision: "4:6:3")
    try await store.save(transcript("r", at: "2026-11-06T10:00:00Z", ["Synthetic garnet words."]), sourceRevision: revision,
                         wallClockAt: nil)
    let first = try #require(try await store.passages(matchingAny: ["garnet"]).passages.first)
    #expect(first.sourceRevision == "4:6:3")
    #expect(first.date == faultDate("2026-11-06T10:00:00Z"))
    let canonical = "r\n0.0\n9.0\nSynthetic garnet words."
    #expect(first.hash == SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined())
    try await store.save(transcript("r", at: "2026-11-06T10:00:00Z", ["Synthetic garnet wordz."]))
    let second = try #require(try await store.passages(matchingAny: ["garnet"]).passages.first)
    #expect(second.sourceRevision == nil)
    #expect(second.hash != first.hash)
    // Review F1: each passage carries the version and covered span of the JSON it was indexed from.
    let saved = try #require(try await store.snapshot(for: "r"))
    #expect(second.version == saved.version && second.version != first.version)
    #expect(second.span == saved.transcript.coveredSpan)
}

// MARK: Benchmark

/// Synthetic words for the benchmark, from a fixed seed.
private struct SeededWords {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    private static let vocabulary = """
        synthetic lantern harbor orchard meadow copper cobalt amber valley river window garden ticket \
        meeting budget lease landlord repair invoice project deadline weekend dinner travel doctor school \
        contrato mañana reunión presupuesto viaje cena médico escuela proyecto factura semana jardín \
        the a and of to in is it that we they for on with about said will would could should
        """.split(separator: " ").map(String.init)
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }
    mutating func sentence(_ count: Int) -> String {
        (0..<count).map { _ in Self.vocabulary[Int(next() % UInt64(Self.vocabulary.count))] }.joined(separator: " ")
    }
}

private func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
}

private func milliseconds(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
}

/// A year of synthetic passages (365 days × 200 passages), indexed by one rebuild, then a 30-day and an
/// all-days question timed 7 times each, interleaved. Prints the median and range; these are CI/macOS
/// numbers, not device proof. Also the exit criterion: a 30-day question finds passages on two or more
/// days, all inside the 30 days.
@Test func aYearOfPassagesBenchmark() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let records = library.appending(path: "recordings", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
    var words = SeededWords(seed: 20_261_210)
    let first = faultDate("2025-12-01T08:00:00Z")
    let days = 365, perDay = 200
    for day in 0..<days {
        let start = first.addingTimeInterval(Double(day) * 86_400)
        let texts = (0..<perDay).map { _ in words.sentence(12) }
        let record = Transcript(recordingID: "bench-\(day)", recordingStart: start, segments: segments(texts, every: 15),
                                engine: .speechAnalyzer, localeIdentifier: "en_US")
        try JSONEncoder().encode(record).write(to: recordFile(library, record.recordingID))
    }
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    let clock = ContinuousClock()
    let indexing = try await clock.measure { try await store.rebuild() }
    let question = ["lease", "landlord", "repair", "contrato"]
    let last30 = "2026-10-31"..."2026-11-29"
    let scoped = try await store.passages(matchingAny: question, days: last30, limit: 12)
    #expect(scoped.complete)
    #expect(scoped.passages.count == 12)
    #expect(scoped.passages.allSatisfy { last30.contains($0.day) })
    #expect(Set(scoped.passages.map(\.day)).count >= 2)

    var thirty: [Double] = [], everything: [Double] = []
    for _ in 0..<7 {
        thirty.append(milliseconds(try await clock.measure {
            let found = try await store.passages(matchingAny: question, days: last30, limit: 12)
            #expect(found.passages.count == 12)
            for hit in found.passages {
                _ = try await store.passages(ofRecording: hit.recordingID, ordinals: max(0, hit.ordinal - 1)...(hit.ordinal + 1))
            }
        }))
        everything.append(milliseconds(try await clock.measure {
            let found = try await store.passages(matchingAny: question, limit: 12)
            #expect(found.passages.count == 12)
            for hit in found.passages {
                _ = try await store.passages(ofRecording: hit.recordingID, ordinals: max(0, hit.ordinal - 1)...(hit.ordinal + 1))
            }
        }))
    }
    func report(_ name: String, _ runs: [Double]) -> String {
        let shown = runs.map { String(format: "%.1f", $0) }.joined(separator: ", ")
        return String(format: "%@: median %.1f ms, range %.1f–%.1f ms over %d runs [%@]", name, median(runs),
                      runs.min() ?? 0, runs.max() ?? 0, runs.count, shown)
    }
    print("PASSAGE-BENCHMARK (CI/macOS, synthetic, \(days) days × \(perDay) passages = \(days * perDay)); "
          + "index rebuild \(String(format: "%.0f", milliseconds(indexing))) ms")
    print("PASSAGE-BENCHMARK " + report("30-day question with neighbours", thirty))
    print("PASSAGE-BENCHMARK " + report("all-days question with neighbours", everything))
}
