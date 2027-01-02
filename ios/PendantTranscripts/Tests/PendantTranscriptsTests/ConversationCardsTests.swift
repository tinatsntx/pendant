import CryptoKit
import Foundation
@testable import PendantConversations
import PendantModels
import PendantModelsTesting
@testable import PendantTranscripts
import Testing

// Phase 2a: conversation cards. Segmentation, generation on charge into Assistant Cache, the read API for
// Today's feed, Private conversations and archive integrity. Synthetic data only.

// MARK: Helpers

let cardsDay1 = "2026-12-01", cardsDay2 = "2026-12-02"

/// A Keeper-shaped recording ID (`device:session:epoch:page:packet`), which the Private check accepts.
func cardsID(_ page: Int) -> String { "synthdev:1:epoch1:\(page):0" }

func cardsDate(_ day: String, _ time: String) -> Date { faultDate("\(day)T\(time)Z") }

func spoken(_ id: String, _ start: Date, _ offset: TimeInterval, _ length: TimeInterval, _ text: String) -> SpokenPassage {
    SpokenPassage(recordingID: id, offset: offset, endOffset: offset + length, start: start.addingTimeInterval(offset), text: text)
}

func cardsTranscript(_ id: String, start: Date, _ segments: [(TimeInterval, TimeInterval, String)]) -> Transcript {
    Transcript(recordingID: id, recordingStart: start,
               segments: segments.map { TranscriptSegment(startOffset: $0.0, endOffset: $0.1, text: $0.2) },
               engine: .speechAnalyzer, localeIdentifier: "en_US")
}

/// Private marks as a fixed set, changeable by a test.
final class TestMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var marked: Set<String>
    init(_ marked: Set<String> = []) { self.marked = marked }
    func mark(_ id: String) { lock.withLock { _ = marked.insert(id) } }
    func privateRecordings(among ids: Set<String>) async -> Set<String> { lock.withLock { ids.intersection(marked) } }
}

/// A flag the sync-batch gate reads, changeable by a test.
final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    private(set) var reads = 0
    init(_ value: Bool = false) { self.value = value }
    func set(_ value: Bool) { lock.withLock { self.value = value } }
    func read() -> Bool { lock.withLock { reads += 1; return value } }
}

struct CardsWorld {
    let root: URL
    let support: URL
    var library: URL { support.appending(path: "Transcript Library", directoryHint: .isDirectory) }
    let store: TranscriptStore
    let cache: ConversationCache

    func generator(writer: ConversationWriter = .extractiveOnly, marks: any PrivacyMarks = TestMarks(),
                   activity: ConversationActivity = ConversationActivity(),
                   progress: ConversationProgress = ConversationProgress(),
                   sync: @escaping @Sendable () async -> Bool = { false },
                   now: @escaping @Sendable () -> Date = { cardsDate(cardsDay2, "23:00:00") }) -> ConversationGenerator {
        ConversationGenerator(store: store, cache: cache, marks: marks, writer: writer, activity: activity,
                              progress: progress, isSyncBatchRunning: sync, now: now)
    }

    func reader(marks: any PrivacyMarks = TestMarks(), activity: ConversationActivity = ConversationActivity()) -> ConversationCardReader {
        ConversationCardReader(store: store, cache: cache, marks: marks, activity: activity)
    }
}

func makeCardsWorld(timeZone: TimeZone = .gmt) throws -> CardsWorld {
    let root = try temporaryDirectory()
    let support = root.appending(path: "support", directoryHint: .isDirectory)
    let store = try TranscriptStore(directory: support.appending(path: "Transcript Library", directoryHint: .isDirectory),
                                    timeZone: timeZone)
    return CardsWorld(root: root, support: support, store: store, cache: ConversationCache(support: support))
}

/// Day 1: three conversations (alpha, then bravo 28 minutes later, then charlie at 11:00). Day 2: one.
func seedCardsLibrary(_ store: TranscriptStore) async throws {
    try await store.save(cardsTranscript(cardsID(10), start: cardsDate(cardsDay1, "09:00:00"), [
        (0, 30, "Amber lantern planning for the harbor festival."),
        (60, 90, "The lantern budget needs two more volunteers."),
    ]))
    try await store.save(cardsTranscript(cardsID(20), start: cardsDate(cardsDay1, "09:30:00"), [
        (0, 40, "Cobalt ferry schedule review for the island route."),
        (300, 330, "Ferry tickets move to the spring timetable."),
    ]))
    try await store.save(cardsTranscript(cardsID(30), start: cardsDate(cardsDay1, "11:00:00"), [
        (0, 20, "Saffron garden watering plan for the dry week."),
        (40, 60, "The garden hose by the shed is cracked."),
    ]))
    try await store.save(cardsTranscript(cardsID(40), start: cardsDate(cardsDay2, "15:00:00"), [
        (0, 25, "Violet bicycle repair at the corner workshop."),
        (50, 75, "The bicycle chain and both brakes get replaced."),
    ]))
}

@Test func partialTimelineIsReadOnlyDropsPrivateWordsAndRefusesReplacedText() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let start = cardsDate(cardsDay1, "10:00:00")
    let id = cardsID(2)
    let revision = RecordingRevision(start: start, duration: 10, revision: "2:2:1")
    try await world.store.save(cardsTranscript(id, start: start, [(0, 8, "Amber pier planning")]),
                               sourceRevision: revision, wallClockAt: nil)
    let snapshot = try await world.store.latestSnapshot(on: cardsDay1, limit: 1)
    let marks = TestMarks()
    let reader = world.reader(marks: marks)
    let first = try await reader.preview(snapshot)
    #expect(first.first?.passages.first?.text == "Amber pier planning")
    #expect(first.first?.modelWritten == false)
    #expect(try await world.store.daysWithSummaries().isEmpty)
    marks.mark(id)
    let hidden = try await reader.preview(snapshot)
    #expect(hidden.count == 1 && hidden[0].notes == nil && hidden[0].passages.isEmpty)
    try await world.store.save(cardsTranscript(id, start: start, [(0, 8, "Updated harbor plan")]),
                               sourceRevision: revision, wallClockAt: nil)
    await #expect(throws: ConversationCacheError.privacyChanged) {
        _ = try await reader.preview(snapshot)
    }
}

@Test func openingAnOlderClipChecksJustThatSourceThenFollowsTheAnchorAfterRegrouping() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    let reader = world.reader(marks: marks)
    let anchor = PassageAnchor(recordingID: cardsID(10), offset: 60)
    let snapshot = try await world.store.openingSnapshot(on: cardsDay1, recordingID: anchor.recordingID)
    #expect(Set(snapshot.transcripts.keys) == [anchor.recordingID])
    let excerpt = try await reader.opening(snapshot, containing: anchor)
    #expect(excerpt?.passages.map(\.offset) == [0, 60])
    #expect(try await reader.opening(snapshot, containing: .init(recordingID: cardsID(20), offset: 60)) == nil)
    #expect(try await reader.opening(snapshot, containing: .init(recordingID: cardsID(10), offset: 59)) == nil)
    let wrongDay = try await world.store.openingSnapshot(on: cardsDay2, recordingID: anchor.recordingID)
    #expect(try await reader.opening(wrongDay, containing: anchor) == nil)
    try await world.store.save(cardsTranscript(cardsID(9), start: cardsDate(cardsDay1, "08:59:00"), [
        (0, 59, "A volunteer arrived before the festival.")
    ]))
    let revised = try await reader.conversation(on: cardsDay1, containing: anchor)
    let all = try await reader.recent(on: cardsDay1)
    #expect(revised?.fingerprint == all.last?.fingerprint)
    #expect(revised?.passages.first?.recordingID == cardsID(9))
    #expect(revised?.clipCount == 2)
    marks.mark(cardsID(10))
    #expect(try await reader.opening(snapshot, containing: anchor) == nil)
    #expect(try await reader.conversation(on: cardsDay1, containing: anchor) == nil)
    try await world.store.save(cardsTranscript(cardsID(10), start: cardsDate(cardsDay1, "09:00:00"), [
        (60, 90, "Updated transcript")
    ]))
    await #expect(throws: ConversationCacheError.privacyChanged) {
        try await world.reader().opening(snapshot, containing: anchor)
    }
}

@Test func openingSnapshotRejectsStaleDatesAndNeverRebuildsTheProjection() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let undated = TestFlag()
    let store = try TranscriptStore(directory: world.root.appending(path: "dated"), timeZone: .gmt,
                                    hasCalendarDate: { _ in !undated.read() })
    let id = cardsID(105)
    let start = cardsDate(cardsDay1, "23:59:59")
    try await store.save(cardsTranscript(id, start: start, [(0, 1, "Before"), (1, 2, "Midnight")]))
    let attempts = await store.rebuildAttempts
    try FileManager.default.removeItem(at: world.root.appending(path: "dated/.transcript-projections"))
    let before = try await store.openingSnapshot(on: cardsDay1, recordingID: id)
    let after = try await store.openingSnapshot(on: cardsDay2, recordingID: id)
    #expect(before.day.passages.map(\.text) == ["Before"])
    #expect(after.day.passages.map(\.text) == ["Midnight"])
    undated.set(true)
    #expect(try await store.openingSnapshot(on: cardsDay1, recordingID: id).transcripts.isEmpty)
    await #expect(throws: CocoaError.self) { try await store.openingSnapshot(on: "../", recordingID: id) }
    #expect(await store.rebuildAttempts == attempts)
}

/// The fixture deliberately blocks a synchronous save checkpoint. Give each
/// side a worker so the blocked save cannot consume the last cooperative
/// thread on a busy Simulator. Reads still use the exact same store actor.
private final class FileReadTestExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "keeper.test.file-read", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

@Test func directLocalReadsStayResponsiveDuringAnUnrelatedSave() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let id = cardsID(5)
    let start = cardsDate(cardsDay1, "10:00:00")
    let saved = cardsTranscript(id, start: start, [(0, 1, "Read while a save is running.")])
    try await world.store.save(saved)
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let resume = DispatchSemaphore(value: 0)
    let timedOut = TestFlag()
    await world.store.setCheckpoint { point in
        guard point == "save.record.write" else { return }
        signal.yield(())
        if resume.wait(timeout: .now() + 5) == .timedOut { timedOut.set(true) }
    }
    let reader = Task(executorPreference: FileReadTestExecutor()) {
        var ready = entered.makeAsyncIterator()
        guard await ready.next() != nil else { throw CocoaError(.fileWriteUnknown) }
        defer { resume.signal() }
        let began = ContinuousClock.now
        let display = try await world.store.displayTranscript(for: id)
        let snapshot = try await world.store.openingSnapshot(on: cardsDay1, recordingID: id)
        let excerpt = try await world.reader().opening(snapshot, containing: .init(recordingID: id, offset: 0))
        return (display, excerpt?.passages.map(\.text), began.duration(to: .now))
    }
    let writer = Task(executorPreference: FileReadTestExecutor()) {
        defer { signal.finish() }
        try await world.store.save(cardsTranscript(cardsID(6), start: start, [(0, 1, "Another clip")]))
    }
    try await writer.value
    let (display, words, elapsed) = try await reader.value
    #expect(!timedOut.read(), "Writer timed out. File and excerpt reads took \(elapsed).")
    #expect(display == saved)
    #expect(words == ["Read while a save is running."])
    if ProcessInfo.processInfo.environment["PENDANT_CONVERSATION_BENCHMARK"] == "1" {
        print("Reading the transcript and excerpt during a blocked save took \(elapsed)")
    }
    #expect(try await world.store.displayTranscript(for: cardsID(99)) == nil)
    try JSONEncoder().encode(saved).write(to: recordFile(world.library, cardsID(6)), options: .atomic)
    await #expect(throws: CocoaError.self) { try await world.store.displayTranscript(for: cardsID(6)) }
}

@Test func scopedReadersRefreshAfterMovesAndRebuildsButIgnoreUnrelatedSaves() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let store = world.store
    let id = cardsID(1)
    let first = cardsDate(cardsDay1, "10:00:00")
    let second = cardsDate(cardsDay2, "10:00:00")
    try await store.save(cardsTranscript(id, start: first, [(0, 1, "First day")]))
    var quietDay = await store.updates(includeStatus: false, on: cardsDay1).makeAsyncIterator()
    var quietClip = await store.updates(includeStatus: false, recordingID: id).makeAsyncIterator()
    #expect(await quietDay.next() != nil)
    #expect(await quietClip.next() != nil)
    try await store.save(cardsTranscript(cardsID(2), start: second, [(0, 1, "Other day")]))
    // Cancelled consumers still drain buffered signals. A nil here proves
    // that an unrelated save never queued an expensive re-read.
    let quiet = Task { () -> Bool in
        withUnsafeCurrentTask { $0?.cancel() }
        let day: Void? = await quietDay.next()
        let clip: Void? = await quietClip.next()
        return day == nil && clip == nil
    }
    #expect(await quiet.value)
    var old = await store.updates(includeStatus: false, on: cardsDay1).makeAsyncIterator()
    var new = await store.updates(includeStatus: false, on: cardsDay2).makeAsyncIterator()
    var sameClip = await store.updates(includeStatus: false, recordingID: id).makeAsyncIterator()
    _ = await old.next()
    _ = await new.next()
    _ = await sameClip.next()
    try await store.save(cardsTranscript(id, start: second, [(0, 1, "Moved")]))
    try await store.save(cardsTranscript(cardsID(2), start: second, [(0, 1, "More words")]))
    let moved = Task { () -> Bool in
        withUnsafeCurrentTask { $0?.cancel() }
        let before: Void? = await old.next()
        let after: Void? = await new.next()
        let clip: Void? = await sameClip.next()
        return before != nil && after != nil && clip != nil
    }
    #expect(await moved.value)
    var rebuilt = await store.updates(includeStatus: false, recordingID: id).makeAsyncIterator()
    _ = await rebuilt.next()
    try await store.rebuild()
    let changed = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await rebuilt.next() != nil
    }
    #expect(await changed.value)
}

@Test func highlightsPreservePricesQuestionsAndContiguousWordsWithoutJoiningRecordings() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let start = cardsDate(cardsDay1, "09:00:00")
    try await world.store.save(cardsTranscript(cardsID(10), start: start, [
        (0, 2, "Can we approve"), (2, 4, "the $49.95 invoice?"),
        (4, 6, "Do not pay"), (6.1, 7, "until Thursday.")
    ]))
    let item = try #require(try await world.reader().recent(on: cardsDay1).first)
    #expect(item.notes?.summary == "Can we approve the $49.95 invoice? Do not pay until Thursday.")
    #expect(item.passages.map(\.offset) == [0, 2, 4, 6.1])
    #expect(await item.find(" APPROVE   the $49.95 ") == [0, 1])
    #expect(await item.find("invoice? Do not pay until Thursday") == [1, 2, 3])
    #expect(await item.find("not pay") == [2])
    #expect(await item.find("   ").isEmpty)
    try await world.store.save(cardsTranscript(cardsID(10), start: start, [(0, 2, "Call the harbor")]))
    try await world.store.save(cardsTranscript(cardsID(11), start: start + 2, [(0, 2, "weather office")]))
    let split = try #require(try await world.reader().recent(on: cardsDay1).first)
    #expect(split.notes?.summary == "Call the harbor. weather office.")
    #expect(await split.find("harbor weather").isEmpty)
}

@Test func highlightTermsKeepInternalApostrophesAndUnicode() {
    let terms = ExtractiveConversationNotes.words("''' 'L'été' it's 'April' 88 ''123'' café acción 東京駅 O'Neil")
    #expect(terms == ["l'été", "april", "café", "acción", "東京駅", "o'neil"])
}

@Test func existingHighlightsRefreshWithoutDiscardingTheSavedTranscriptOrChangingPrivateCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let id = cardsID(10)
    try await world.store.save(cardsTranscript(id, start: cardsDate(cardsDay1, "09:00:00"), [
        (0, 2, "Can we approve"), (2, 4, "the $49.95 invoice?"),
        (4, 6, "Do not pay"), (6.1, 7, "until Thursday.")
    ]))
    let versions = await world.store.versions(of: [id])
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    let day = try #require(try await world.cache.day(cardsDay1))
    let row = try #require(day.conversations.first)
    let old = StoredConversation(id: row.id, day: row.day, start: row.start, end: row.end, sources: row.sources,
        firstPassage: row.firstPassage, sourceFingerprint: row.sourceFingerprint, isPrivate: false,
        notes: ConversationNotes(title: "Old", summary: "Can we approve. until Thursday.", topics: []),
        engine: .extractive, writer: "extractive#extractive-1", modelID: nil, promptVersion: "extractive-1",
        generatedAt: row.generatedAt)
    try await world.cache.replaceDay(StoredDay(day: day.day, timeZone: day.timeZone, fingerprint: day.fingerprint,
                                               generatedAt: day.generatedAt, conversations: [old]))
    let target = "Can we approve the $49.95 invoice? Do not pay until Thursday."
    let reader = world.reader()
    #expect(try await reader.conversation(on: cardsDay1, containing: row.firstPassage)?.notes?.summary == target)
    let card = try #require(try await reader.cards(for: cardsDay1).cards.first)
    guard case .ready(let notes, .extractive) = card.state else { Issue.record("Expected local notes"); return }
    #expect(notes.summary == target)
    let marks = TestMarks()
    marks.mark(id)
    #expect(try await world.reader(marks: marks).recent(on: cardsDay1).first?.notes == nil)
    #expect(try await world.cache.day(cardsDay1)?.conversations.first == old)
    #expect(try await world.generator().needsWork())
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(try await world.cache.day(cardsDay1)?.conversations.first?.notes?.summary == target)
    #expect(await world.store.versions(of: [id]) == versions)
}

@Test func answersPreferThePhraseAndIgnoreDiacriticAndCaseDifferences() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let start = cardsDate(cardsDay1, "09:00:00")
    try await world.store.save(cardsTranscript(cardsID(10), start: start, [
        (0, 1, "The invoice was discussed at the harbor."),
        (3, 4, "Did José pay the harbor invoice?"),
        (5, 6, "Do we know about it?")
    ]))
    let item = try #require(try await world.reader().recent(on: cardsDay1).first)
    #expect(item.matches("What about the harbor invoice?") == [1, 0])
    #expect(item.matches("Jose") == [1])
    #expect(item.matches("harbor invoice", limit: 1) == [1])
    #expect(item.matches("invoice", limit: -1).isEmpty)
    #expect(await item.find("Jose") == [1])
    #expect(await item.find("harbor invoice") == [1])
    #expect(await item.find("harbor. Did").isEmpty)
}

/// Opt-in release comparison of the original tap path and the read-only opening.
/// Same synthetic day, same store, same marks, and identical words in both results.
@Test func benchmarkOpeningASavedConversation() async throws {
    guard ProcessInfo.processInfo.environment["PENDANT_CONVERSATION_BENCHMARK"] == "1" else { return }
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    let base = cardsDate(cardsDay1, "05:00:00")
    for clip in 1...144 {
        let start = base.addingTimeInterval(Double(clip * 300))
        let segments: [(TimeInterval, TimeInterval, String)] = (0..<60).map { index in
            let offset = Double(index * 2)
            return (offset, offset + 1.9, "Review the harbor plan \(clip) and check lantern number \(index).")
        }
        var transcript = cardsTranscript(cardsID(clip), start: start, segments)
        transcript.sourceRevision = .init(start: start, duration: 120, revision: "\(clip):\(clip):1")
        try JSONEncoder().encode(transcript).write(to: recordFile(world.library, transcript.recordingID))
    }
    try await world.store.rebuild()
    let reader = world.reader()
    let anchor = PassageAnchor(recordingID: cardsID(23), offset: 0)
    func previous() async throws -> [SpokenPassage] {
        try await reader.recent(on: cardsDay1).first { $0.passages.contains { $0.anchor == anchor } }?.passages ?? []
    }
    func selected() async throws -> [SpokenPassage] {
        let snapshot = try await world.store.openingSnapshot(on: cardsDay1, recordingID: anchor.recordingID)
        return try await reader.opening(snapshot, containing: anchor)?.passages ?? []
    }
    let expected = try await previous()
    #expect(expected.count == 60)
    #expect(try await selected() == expected)
    var all: [Duration] = [], one: [Duration] = [], complete: [Duration] = []
    for trial in 0..<7 {
        for measureFullDay in [trial.isMultiple(of: 2), !trial.isMultiple(of: 2)] {
            let start = ContinuousClock.now
            let result = try await (measureFullDay ? previous() : selected())
            let elapsed = start.duration(to: .now)
            if measureFullDay { all.append(elapsed) } else { one.append(elapsed) }
            #expect(result == expected)
        }
        let start = ContinuousClock.now
        let detail = try await reader.conversation(on: cardsDay1, containing: anchor)
        complete.append(start.duration(to: .now))
        #expect(detail?.passages == expected)
    }
    print("144 clips, 8,640 passages. Medians of 7 reads. Whole day \(all.sorted()[3]), selected clip \(one.sorted()[3]), checked conversation \(complete.sorted()[3])")
}

@Test func recentConversationsAppearBeforeDailyNotesAndDropPrivateWords() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    let reader = world.reader(marks: marks)
    let rows = try await reader.recent(on: cardsDay1)
    #expect(rows.map { $0.passages.first?.recordingID } == [cardsID(30), cardsID(20), cardsID(10)])
    #expect(rows.allSatisfy { $0.notes != nil && !$0.modelWritten })
    let item = try #require(rows.last)
    #expect(item.matches("What was the budget?") == [1])
    let local = ConversationWriter(provider: replyProvider("Two more volunteers [2]."))
    #expect(try await reader.answer("What was the budget?", about: item, with: local) == "Two more volunteers [2].")
    let cloud = ConversationWriter(provider: replyProvider(locality: .cloud))
    #expect(try await reader.answer("Budget?", about: item, with: cloud) == nil)
    #expect(try await world.store.daysWithSummaries().isEmpty)
    marks.mark(cardsID(20))
    let marked = try await reader.recent(on: cardsDay1)
    #expect(marked.count == 3)
    #expect(marked.filter { $0.notes == nil && $0.passages.isEmpty }.count == 1)
    #expect(!marked.flatMap(\.passages).contains { $0.recordingID == cardsID(20) })
    marks.mark(cardsID(10))
    await #expect(throws: ConversationCacheError.privacyChanged) {
        try await reader.answer("Budget?", about: item, with: local)
    }
}

/// Every file under `folder` with a digest of its bytes.
func fileDigests(_ folder: URL) -> [String: String] {
    var result: [String: String] = [:]
    for path in FileManager.default.subpaths(atPath: folder.path) ?? [] {
        let url = folder.appending(path: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let data = try? Data(contentsOf: url) else { continue }
        result[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    return result
}

let scriptedReply = #"{"title":"Synthetic planning talk","summary":"Two neighbours plan a lantern walk.","topics":[{"title":"Lantern budget","passage":2}]}"#

func replyProvider(_ reply: String = scriptedReply, locality: Locality = .onDevice, probe: ScriptProbe = ScriptProbe()) -> ScriptedModelProvider {
    ScriptedModelProvider(script: [.text(reply), .finish], locality: locality, probe: probe)
}

// MARK: Segmentation

@Test func threeInternalGapsYieldFourConversations() {
    let start = cardsDate(cardsDay1, "08:00:00")
    let id = cardsID(1)
    let passages = [
        spoken(id, start, 0, 30, "First talk opens."), spoken(id, start, 60, 30, "First talk goes on."),
        spoken(id, start, 1_000, 30, "Second talk."),                                    // 910 s of silence
        spoken(id, start, 2_000, 30, "Third talk."), spoken(id, start, 2_100, 30, "Third talk again."), // 970 s
        spoken(id, start, 3_500, 30, "Fourth talk."),                                    // 1,370 s
    ]
    let spans = ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [])
    #expect(spans.count == 4)
    #expect(spans.map(\.passages.count) == [2, 1, 2, 1])
    #expect(spans.map(\.firstPassage.offset) == [0, 1_000, 2_000, 3_500])
    #expect(spans[0].end == start.addingTimeInterval(90))
}

@Test func silenceShorterThanTheGapKeepsOneConversation() {
    let start = cardsDate(cardsDay1, "08:00:00")
    let id = cardsID(1)
    // 9 minutes 59 seconds of silence between each pair.
    let passages = (0..<4).map { spoken(id, start, TimeInterval($0) * 629, 30, "Passage \($0).") }
    #expect(ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: []).count == 1)
    // Exactly the threshold splits.
    let atGap = [spoken(id, start, 0, 30, "One."), spoken(id, start, 630, 30, "Two.")]
    #expect(ConversationSegmenter.split(atGap, day: cardsDay1, privateRecordings: []).count == 2)
}

@Test func aNewRecordingAfterAGapStartsAConversation() {
    let start = cardsDate(cardsDay1, "08:00:00")
    let one = cardsID(1), two = cardsID(2)
    // Three minutes between recordings: under the silence gap, over the recording gap.
    let gapped = [spoken(one, start, 0, 60, "End of the first recording."),
                  spoken(two, start.addingTimeInterval(240), 0, 30, "A new recording.")]
    #expect(ConversationSegmenter.split(gapped, day: cardsDay1, privateRecordings: []).count == 2)
    // A recording split with no gap continues the conversation.
    let continuous = [spoken(one, start, 0, 60, "Talk before the split."),
                      spoken(two, start.addingTimeInterval(65), 0, 30, "Talk after the split.")]
    let joined = ConversationSegmenter.split(continuous, day: cardsDay1, privateRecordings: [])
    #expect(joined.count == 1)
    #expect(joined[0].sources.map(\.recordingID) == [one, two])
    // Within one recording, three minutes of silence does not split.
    let same = [spoken(one, start, 0, 60, "Talk."), spoken(one, start, 240, 30, "More talk.")]
    #expect(ConversationSegmenter.split(same, day: cardsDay1, privateRecordings: []).count == 1)
}

@Test func aLongConversationIsCutAtTheLongestDuration() {
    let start = cardsDate(cardsDay1, "08:00:00")
    let id = cardsID(1)
    // A passage every five minutes for five hours.
    let passages = (0..<60).map { spoken(id, start, TimeInterval($0) * 300, 60, "Talk \($0).") }
    let spans = ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [])
    #expect(spans.count == 3)
    #expect(spans.allSatisfy { $0.start.distance(to: $0.passages.last!.start) < ConversationRules.standard.longestConversation })
}

@Test func privateAndOtherPassagesNeverShareAConversation() {
    let start = cardsDate(cardsDay1, "08:00:00")
    let open = cardsID(1), hidden = cardsID(2)
    let passages = [spoken(open, start, 0, 60, "Open talk."),
                    spoken(hidden, start.addingTimeInterval(61), 0, 30, "Private talk."),
                    spoken(open, start, 100, 30, "Open talk again.")]
    let spans = ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [hidden])
    #expect(spans.map(\.isPrivate) == [false, true, false])
}

@Test func blankPassagesAndEmptyDaysYieldNoConversations() {
    let start = cardsDate(cardsDay1, "08:00:00")
    #expect(ConversationSegmenter.split([], day: cardsDay1, privateRecordings: []).isEmpty)
    #expect(ConversationSegmenter.split([spoken(cardsID(1), start, 0, 5, "  \n ")], day: cardsDay1, privateRecordings: []).isEmpty)
}

@Test func segmentationIsDeterministicWhateverTheOrder() {
    let start = cardsDate(cardsDay1, "08:00:00")
    let passages = [spoken(cardsID(1), start, 0, 30, "A."), spoken(cardsID(2), start, 2_000, 30, "B."),
                    spoken(cardsID(1), start, 40, 30, "C."), spoken(cardsID(3), start, 4_000, 30, "D.")]
    let forward = ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [])
    let backward = ConversationSegmenter.split(passages.reversed(), day: cardsDay1, privateRecordings: [])
    #expect(forward == backward)
    #expect(forward.map(\.id) == backward.map(\.id))
    // The fingerprint follows the text, the privacy and the rules.
    var changed = passages
    changed[0] = spoken(cardsID(1), start, 0, 30, "A, edited.")
    #expect(ConversationSegmenter.split(changed, day: cardsDay1, privateRecordings: [])[0].fingerprint != forward[0].fingerprint)
    #expect(ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [cardsID(1)])[0].fingerprint
            != forward[0].fingerprint)
    let rules = ConversationRules(silenceGap: 900, recordingGap: 120, longestConversation: 7_200)
    #expect(ConversationSegmenter.split(passages, day: cardsDay1, privateRecordings: [], rules: rules)[0].fingerprint
            != forward[0].fingerprint)
}

/// Conversations follow the day listing's grouping: a talk across local midnight continues on the next
/// day's cards, in the store's zone, not UTC.
@Test func conversationsFollowTheStoresDayGrouping() async throws {
    let zone = try #require(TimeZone(identifier: "America/Chicago"))
    let world = try makeCardsWorld(timeZone: zone)
    defer { try? FileManager.default.removeItem(at: world.root) }
    // 23:50 local on 1 December is 05:50 UTC on 2 December.
    try await world.store.save(cardsTranscript(cardsID(50), start: cardsDate(cardsDay2, "05:50:00"), [
        (0, 60, "Late talk before midnight."), (420, 480, "Still talking before midnight."),
        (660, 720, "Talking after midnight."),
    ]))
    let before = try await world.reader().cards(for: cardsDay1)
    let after = try await world.reader().cards(for: cardsDay2)
    #expect(before.cards.count == 1)
    #expect(before.cards[0].end == cardsDate(cardsDay2, "05:58:00"))
    #expect(after.cards.count == 1)
    #expect(after.cards[0].firstPassage == PassageAnchor(recordingID: cardsID(50), offset: 660))
}

// MARK: Generation on charge

@Test func aChargeRunWritesCardsWhoseTopicsPlayFromTheirFirstPassage() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    #expect(try await world.reader().cards(for: cardsDay1).state == .notGenerated)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)

    let day = try await world.reader().cards(for: cardsDay1)
    #expect(day.state == .ready)
    #expect(day.cards.count == 3)
    #expect(day.cards.map(\.start) == [cardsDate(cardsDay1, "09:00:00"), cardsDate(cardsDay1, "09:30:00"),
                                       cardsDate(cardsDay1, "11:00:00")])
    let first = day.cards[0]
    guard case .ready(let notes, let engine) = first.state else { Issue.record("not ready"); return }
    #expect(engine == .extractive)
    #expect(notes.title.lowercased().hasPrefix("lantern"))
    #expect(!notes.summary.isEmpty)
    #expect(first.duration == 90)
    #expect(first.firstPassage == PassageAnchor(recordingID: cardsID(10), offset: 0))
    // Each topic plays from the first passage that mentions it.
    #expect(!notes.topics.isEmpty)
    let passages = [(0.0, "Amber lantern planning for the harbor festival."), (60.0, "The lantern budget needs two more volunteers.")]
    for topic in notes.topics {
        let firstMention = try #require(passages.first { $0.1.lowercased().contains(topic.title.lowercased()) })
        #expect(topic.anchor == PassageAnchor(recordingID: cardsID(10), offset: firstMention.0), "\(topic.title)")
    }
    let stored = try #require(try await world.cache.day(cardsDay1))
    #expect(stored.conversations.allSatisfy { $0.promptVersion == ConversationWriter.extractiveVersion && $0.modelID == nil })
    #expect(stored.conversations.map(\.sources) == [[ConversationSource(recordingID: cardsID(10), startOffset: 0, endOffset: 90)],
                                                    [ConversationSource(recordingID: cardsID(20), startOffset: 0, endOffset: 330)],
                                                    [ConversationSource(recordingID: cardsID(30), startOffset: 0, endOffset: 60)]])
    #expect(try await world.reader().cards(for: cardsDay2).cards.count == 1)
}

/// Exit criterion: three internal gaps in a day yield four cards, end to end.
@Test func threeGapsInADayYieldFourCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await world.store.save(cardsTranscript(cardsID(60), start: cardsDate(cardsDay1, "08:00:00"), [
        (0, 30, "Morning standup about the gallery move."), (60, 90, "The gallery crates arrive Thursday."),
        (1_000, 1_030, "Lunch order for the whole team."),
        (2_000, 2_030, "Afternoon call about the printer lease."), (2_100, 2_130, "The printer lease ends in March."),
        (3_500, 3_530, "Evening note about the dentist appointment."),
    ]))
    _ = try await world.generator().run(until: .distantFuture)
    let day = try await world.reader().cards(for: cardsDay1)
    #expect(day.cards.count == 4)
    #expect(day.state == .ready)
    #expect(try await world.cache.day(cardsDay1)?.conversations.count == 4)
}

@Test func aLimitedPassWritesTheLatestConversationFirstAndKeepsTheDayInOrder() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    let writer = ConversationWriter(provider: replyProvider(probe: probe))
    #expect(try await world.generator(writer: writer).run(until: .distantFuture, onlyDays: [cardsDay1]) == .finished)
    let order = probe.requests.compactMap { request -> String? in
        guard case .recordings(let ids) = request.sources else { return nil }
        return ids.first
    }
    #expect(order == [cardsID(30), cardsID(20), cardsID(10)])
    let cards = try await world.reader().cards(for: cardsDay1).cards
    #expect(cards.map(\.start) == [cardsDate(cardsDay1, "09:00:00"), cardsDate(cardsDay1, "09:30:00"),
                                  cardsDate(cardsDay1, "11:00:00")])
}

@Test func playbackLabelsSurviveTheConversationCache() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let response = #"{"title":"The lighthouse","summary":"A scripted episode.","playback":true,"topics":[]}"#
    let writer = ConversationWriter(provider: replyProvider(response))
    #expect(ConversationWriter.promptVersion != "conversation-cards-1")
    #expect(try await world.generator(writer: writer).run(until: .distantFuture) == .finished)
    let card = try await world.reader().cards(for: cardsDay1).cards[0]
    guard case .ready(let notes, _) = card.state else { Issue.record("missing notes"); return }
    #expect(notes.title == "Likely playback · The lighthouse")
}

@Test func theOnDeviceModelWritesTheNotesThroughTheProvider() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    let writer = ConversationWriter(provider: replyProvider(probe: probe))
    #expect(try await world.generator(writer: writer).run(until: .distantFuture) == .finished)
    #expect(probe.requests.count == 4)
    for request in probe.requests {
        #expect(request.feature == .conversations)
        #expect(request.background)
        #expect(request.output == .json(schema: nil))
        guard case .recordings(let ids) = request.sources else { Issue.record("sources not named"); continue }
        #expect(ids.count == 1)
    }
    let card = try await world.reader().cards(for: cardsDay1).cards[0]
    guard case .ready(let notes, let engine) = card.state else { Issue.record("not ready"); return }
    #expect(engine == .onDeviceModel)
    #expect(notes.title == "Synthetic planning talk")
    #expect(notes.topics == [ConversationTopic(title: "Lantern budget", anchor: PassageAnchor(recordingID: cardsID(10), offset: 60))])
    let stored = try #require(try await world.cache.day(cardsDay1)?.conversations.first)
    #expect(stored.modelID == "fake/scripted")
    #expect(stored.promptVersion == ConversationWriter.promptVersion)
    #expect(stored.writer == "fake/scripted#\(ConversationWriter.promptVersion)")
    // A second run with the same writer and transcripts asks nothing.
    #expect(try await world.generator(writer: writer).run(until: .distantFuture) == .finished)
    #expect(probe.requests.count == 4)
}

@Test func aProviderOffThePhoneIsNeverAsked() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    for locality in [Locality.cloud, .homeNetwork] {
        let probe = ScriptProbe()
        let writer = ConversationWriter(provider: replyProvider(locality: locality, probe: probe))
        try? FileManager.default.removeItem(at: world.cache.directory)
        let fresh = ConversationCache(support: world.support)
        let generator = ConversationGenerator(store: world.store, cache: fresh, marks: TestMarks(), writer: writer,
                                              activity: ConversationActivity(), isSyncBatchRunning: { false })
        #expect(try await generator.run(until: .distantFuture) == .finished)
        #expect(probe.requests.isEmpty)
        #expect(try await fresh.day(cardsDay1)?.conversations.allSatisfy { $0.engine == .extractive } == true)
    }
}

@Test(arguments: ["not json", #"{"title":"","summary":"x","topics":[]}"#,
                  #"{"title":"T","summary":"S","topics":[{"title":"Far","passage":9}]}"#])
func anUnusableModelAnswerFallsBackToExtractiveNotes(_ reply: String) async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    _ = try await world.generator(writer: ConversationWriter(provider: replyProvider(reply, probe: probe))).run(until: .distantFuture)
    #expect(probe.requests.count == 4)
    let stored = try #require(try await world.cache.day(cardsDay1))
    #expect(stored.conversations.allSatisfy { $0.engine == .extractive && $0.notes?.title.isEmpty == false })
    // The model was tried, so the same writer does not ask again for the same passages.
    _ = try await world.generator(writer: ConversationWriter(provider: replyProvider(reply, probe: probe))).run(until: .distantFuture)
    #expect(probe.requests.count == 4)
}

@Test func aModelThatBecomesAvailableRewritesExtractiveCardsAndIsKeptWithoutIt() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    _ = try await world.generator().run(until: .distantFuture)
    let probe = ScriptProbe()
    _ = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe))).run(until: .distantFuture)
    #expect(probe.requests.count == 4)
    #expect(try await world.cache.day(cardsDay1)?.conversations.allSatisfy { $0.engine == .onDeviceModel } == true)
    // Without the model later, the model's cards stay.
    _ = try await world.generator().run(until: .distantFuture)
    #expect(try await world.cache.day(cardsDay1)?.conversations.allSatisfy { $0.engine == .onDeviceModel } == true)
}

/// Exit criterion: re-transcription regenerates cards. Only the changed conversation is written again.
@Test func reTranscriptionRegeneratesItsCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let clock = TestClock(cardsDate(cardsDay2, "23:00:00"))
    _ = try await world.generator(now: { clock.read() }).run(until: .distantFuture)
    let before = try #require(try await world.cache.day(cardsDay1))

    clock.advance(3_600)
    try await world.store.save(cardsTranscript(cardsID(20), start: cardsDate(cardsDay1, "09:30:00"), [
        (0, 40, "Indigo kayak rental for the river trip."), (300, 330, "The kayak rental opens at nine."),
    ]))
    #expect(try await world.reader().cards(for: cardsDay1).cards.map(\.state.isReady) == [true, false, true])
    #expect(try await world.generator(now: { clock.read() }).run(until: .distantFuture) == .finished)
    let after = try #require(try await world.cache.day(cardsDay1))
    #expect(after.fingerprint != before.fingerprint)
    #expect(after.conversations[0] == before.conversations[0])
    #expect(after.conversations[2] == before.conversations[2])
    #expect(after.conversations[1].sourceFingerprint != before.conversations[1].sourceFingerprint)
    #expect(after.conversations[1].notes?.title.lowercased().contains("kayak") == true)
    #expect(after.conversations[1].generatedAt == clock.read())
    #expect(try await world.reader().cards(for: cardsDay1).state == .ready)
}

/// A recording that grows (more passages saved for it) regenerates the conversations it now feeds.
@Test func aGrownRecordingRegeneratesItsCards() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    _ = try await world.generator().run(until: .distantFuture)
    try await world.store.save(cardsTranscript(cardsID(10), start: cardsDate(cardsDay1, "09:00:00"), [
        (0, 30, "Amber lantern planning for the harbor festival."),
        (60, 90, "The lantern budget needs two more volunteers."),
        (120, 150, "Paper lanterns cost less than glass ones."),
    ]))
    let stale = try await world.reader().cards(for: cardsDay1)
    #expect(stale.cards[0].state == .notGenerated)
    _ = try await world.generator().run(until: .distantFuture)
    let card = try await world.reader().cards(for: cardsDay1).cards[0]
    #expect(card.state.isReady)
    #expect(card.end == cardsDate(cardsDay1, "09:02:30"))
}

/// Exit criterion: a deleted cache rebuilds on the next charge run.
@Test func aDeletedCacheRebuildsOnTheNextChargeRun() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    _ = try await world.generator().run(until: .distantFuture)
    let before = try #require(try await world.cache.day(cardsDay1))
    try FileManager.default.removeItem(at: world.cache.directory)

    let cache = ConversationCache(support: world.support)
    let reader = ConversationCardReader(store: world.store, cache: cache, marks: TestMarks(), activity: ConversationActivity())
    #expect(try await reader.cards(for: cardsDay1).state == .notGenerated)
    #expect(!FileManager.default.fileExists(atPath: cache.url.path), "reading created the cache")
    let generator = ConversationGenerator(store: world.store, cache: cache, marks: TestMarks(), writer: .extractiveOnly,
                                          activity: ConversationActivity(), isSyncBatchRunning: { false },
                                          now: { cardsDate(cardsDay2, "23:00:00") })
    #expect(try await generator.run(until: .distantFuture) == .finished)
    #expect(try await cache.day(cardsDay1) == before)
    #expect(try await reader.cards(for: cardsDay1).state == .ready)
}

@Test(arguments: ["garbage", "newer", "truncated", "foreign"])
func anUnusableCacheFileIsDroppedAndRebuilt(_ damage: String) async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    _ = try await world.generator().run(until: .distantFuture)
    let before = try #require(try await world.cache.day(cardsDay1))
    let url = world.cache.url
    switch damage {
    case "garbage":
        try Data(repeating: 0x5a, count: 8_192).write(to: url)
    case "newer":
        try SQLiteDatabase(url: url).execute("PRAGMA user_version = 99")
    case "truncated":
        let data = try Data(contentsOf: url)
        try data.prefix(data.count / 2).write(to: url)
    default:
        try FileManager.default.removeItem(at: url)
        try SQLiteDatabase(url: url).execute("CREATE TABLE unrelated (x TEXT)")
    }
    let cache = ConversationCache(support: world.support)
    let reader = ConversationCardReader(store: world.store, cache: cache, marks: TestMarks(), activity: ConversationActivity())
    #expect(try await reader.cards(for: cardsDay1).state == .notGenerated, "\(damage)")
    let generator = ConversationGenerator(store: world.store, cache: cache, marks: TestMarks(), writer: .extractiveOnly,
                                          activity: ConversationActivity(), isSyncBatchRunning: { false },
                                          now: { cardsDate(cardsDay2, "23:00:00") })
    #expect(try await generator.run(until: .distantFuture) == .finished, "\(damage)")
    #expect(try await cache.day(cardsDay1) == before, "\(damage)")
    var version: Int64 = -1
    try SQLiteDatabase(url: url).query("PRAGMA user_version") { version = SQLiteDatabase.int64($0, 0) }
    #expect(version == Int64(ConversationCache.schemaVersion))
}

@Test func theCacheFolderIsExcludedFromBackup() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await world.cache.prepare()
    let values = try world.cache.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
    #expect(world.cache.url.lastPathComponent == "conversations.sqlite3")
    #expect(world.cache.directory.lastPathComponent == "Assistant Cache")
}

/// Days whose transcripts are gone lose their cards.
@Test func cardsForDaysWithoutTranscriptsAreRemoved() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    try await world.cache.prepare()
    try await world.cache.replaceDay(StoredDay(day: "2026-11-20", timeZone: "GMT", fingerprint: "old", generatedAt: Date(timeIntervalSinceReferenceDate: 0),
                                               conversations: []))
    _ = try await world.generator().run(until: .distantFuture)
    #expect(try await world.cache.days() == [cardsDay1, cardsDay2])
}

// MARK: Sync batches, deadlines and cancellation

/// Exit criterion: no generation during a sync batch.
@Test func nothingIsGeneratedWhileASyncBatchRuns() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    let flag = TestFlag(true)
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)),
                                            sync: { flag.read() }).run(until: .distantFuture)
    #expect(outcome == .stoppedForSync)
    #expect(outcome.needsAnotherRun)
    #expect(probe.requests.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: world.cache.url.path))
    // Once the batch ends, the next run writes everything.
    flag.set(false)
    #expect(try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)),
                                      sync: { flag.read() }).run(until: .distantFuture) == .finished)
    #expect(probe.requests.count == 4)
}

/// A batch that starts mid-run stops generation at once, and the day under way is not written in part.
@Test func aSyncBatchStartingMidRunStopsGenerationAndLeavesNoPartialDay() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    let outcome = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe)),
                                            sync: { probe.requests.count >= 2 }).run(until: .distantFuture)
    #expect(outcome == .stoppedForSync)
    // Day 2 (one conversation) was written first; day 1 stopped after its first conversation.
    #expect(probe.requests.count == 2)
    #expect(try await world.cache.day(cardsDay2)?.conversations.count == 1)
    #expect(try await world.cache.day(cardsDay1) == nil)
    #expect(try await world.reader().cards(for: cardsDay1).state == .notGenerated)
}

@Test func theDeadlineStopsTheRunBetweenWholeDays() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let deadline = cardsDate(cardsDay2, "23:00:00")
    #expect(try await world.generator(now: { deadline }).run(until: deadline) == .deadlineReached)
    #expect(try await world.cache.days().isEmpty)
    // Each clock read moves a minute; the deadline falls inside day 1.
    let clock = TestClock(deadline.addingTimeInterval(-300), step: 60)
    #expect(try await world.generator(now: { clock.read() }).run(until: deadline) == .deadlineReached)
    #expect(try await world.cache.days() == [cardsDay2])
    #expect(try await world.cache.day(cardsDay1) == nil)
    #expect(try await world.generator().run(until: .distantFuture) == .finished)
    #expect(try await world.cache.days() == [cardsDay1, cardsDay2])
}

@Test func cancellingTheRunLeavesNoPartialDay() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let probe = ScriptProbe()
    let hanging = ScriptedModelProvider(script: [.hang], probe: probe)
    let generator = world.generator(writer: ConversationWriter(provider: hanging))
    let run = Task { try await generator.run(until: .distantFuture) }
    while probe.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    run.cancel()
    await #expect(throws: CancellationError.self) { try await run.value }
    #expect(try await world.cache.days().isEmpty)
}

@Test func onlyOneRunAtATime() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let activity = ConversationActivity()
    let probe = ScriptProbe()
    let generator = world.generator(writer: ConversationWriter(provider: ScriptedModelProvider(script: [.hang], probe: probe)),
                                    activity: activity)
    let run = Task { try await generator.run(until: .distantFuture) }
    while probe.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    #expect(activity.generatingDay == cardsDay2)
    #expect(try await world.reader(activity: activity).cards(for: cardsDay2).state == .generating)
    #expect(try await world.generator(activity: activity).run(until: .distantFuture) == .alreadyRunning)
    run.cancel()
    _ = try? await run.value
    #expect(activity.generatingDay == nil)
    #expect(!activity.isRunning)
}

// MARK: Private

/// A Private recording gets no generated text: the model never sees its passages, the extractive writer
/// writes nothing for it, the cache holds no text for it, and its card shows the time range only.
@Test func aPrivateRecordingGetsNoGeneratedText() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks([cardsID(20)])
    for useModel in [false, true] {
        let probe = ScriptProbe()
        let writer = useModel ? ConversationWriter(provider: replyProvider(probe: probe)) : .extractiveOnly
        try? FileManager.default.removeItem(at: world.cache.directory)
        let cache = ConversationCache(support: world.support)
        let generator = ConversationGenerator(store: world.store, cache: cache, marks: marks, writer: writer,
                                              activity: ConversationActivity(), isSyncBatchRunning: { false })
        #expect(try await generator.run(until: .distantFuture) == .finished)
        #expect(probe.requests.count == (useModel ? 3 : 0))
        for request in probe.requests {
            let text = request.messages.map(\.text).joined() + (request.system ?? "")
            #expect(!text.contains("Cobalt") && !text.contains("erry"))
            guard case .recordings(let ids) = request.sources else { Issue.record("sources not named"); continue }
            #expect(!ids.contains(cardsID(20)))
        }
        let row = try #require(try await cache.day(cardsDay1)?.conversations[1])
        #expect(row.isPrivate && row.notes == nil && row.engine == nil && row.modelID == nil)
        let reader = ConversationCardReader(store: world.store, cache: cache, marks: marks, activity: ConversationActivity())
        let card = try await reader.cards(for: cardsDay1).cards[1]
        #expect(card.state == .private)
        #expect(card.topics.isEmpty)
        #expect(card.start == cardsDate(cardsDay1, "09:30:00") && card.duration == 330)
        // Not a word of it anywhere in the cache file.
        let raw = try Data(contentsOf: cache.url)
        for word in ["Cobalt", "cobalt", "ferry", "Ferry", "timetable", "island"] {
            #expect(raw.range(of: Data(word.utf8)) == nil, "\(word)")
        }
    }
}

/// Marking a recording Private after its card was written hides the text at once, and the next run
/// removes it from the cache.
@Test func markingPrivateLaterHidesTheTextAtOnceAndTheNextRunDropsIt() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    let marks = TestMarks()
    _ = try await world.generator(marks: marks).run(until: .distantFuture)
    #expect(try await world.reader(marks: marks).cards(for: cardsDay1).cards[1].state.isReady)
    marks.mark(cardsID(20))
    #expect(try await world.reader(marks: marks).cards(for: cardsDay1).cards[1].state == .private)
    _ = try await world.generator(marks: marks).run(until: .distantFuture)
    let row = try #require(try await world.cache.day(cardsDay1)?.conversations[1])
    #expect(row.isPrivate && row.notes == nil)
}

/// A recording ID Keeper could not mark counts as Private, as in the shared source check.
@Test func aRecordingIDKeeperCouldNotMarkCountsAsPrivate() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await world.store.save(cardsTranscript("not-a-keeper-id", start: cardsDate(cardsDay1, "09:00:00"),
                                               [(0, 30, "Opal notes from an unknown source.")]))
    let probe = ScriptProbe()
    _ = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe))).run(until: .distantFuture)
    #expect(probe.requests.isEmpty)
    #expect(try await world.reader().cards(for: cardsDay1).cards.map(\.state) == [.private])
}

// MARK: Archive integrity

/// Exit criterion (2a part): nothing is written to transcript JSON, `summaries/` or the daily Markdown,
/// and a pre-upgrade daily note stays searchable with its passages' playback anchors.
@Test func cardsLeaveTranscriptsDailyNotesAndMarkdownUntouched() async throws {
    let world = try makeCardsWorld()
    defer { try? FileManager.default.removeItem(at: world.root) }
    try await seedCardsLibrary(world.store)
    try await DailySummarizer(model: nil).regenerateChangedDays(in: world.store)
    let note = try #require(try await world.store.transcriptDay(cardsDay1).summary)
    let before = fileDigests(world.library)
    #expect(before.keys.contains { $0.hasPrefix("summaries/") } && before.keys.contains { $0.hasPrefix("transcripts/") })

    let probe = ScriptProbe()
    _ = try await world.generator(writer: ConversationWriter(provider: replyProvider(probe: probe))).run(until: .distantFuture)
    _ = try await world.reader().cards(for: cardsDay1)
    _ = try await world.reader().cards(for: cardsDay2)
    #expect(fileDigests(world.library) == before)
    // Only the cache was added beside the library.
    let siblings = try FileManager.default.contentsOfDirectory(atPath: world.support.path).sorted()
    #expect(siblings == ["Assistant Cache", "Transcript Library"])

    // The daily note is still found and still opens with passage playback.
    let relaunched = try TranscriptStore(directory: world.library, timeZone: .gmt)
    #expect(try await relaunched.searchSummaries("lantern").map(\.day).contains(cardsDay1))
    let day = try await relaunched.transcriptDay(cardsDay1)
    #expect(day.summary == note)
    #expect(day.passages.first.map { PassageAnchor(recordingID: $0.recordingID, offset: $0.offset) }
            == PassageAnchor(recordingID: cardsID(10), offset: 0))
}

// MARK: Test support

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private let step: TimeInterval
    init(_ start: Date, step: TimeInterval = 0) {
        current = start
        self.step = step
    }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    func read() -> Date {
        lock.withLock {
            defer { current = current.addingTimeInterval(step) }
            return current
        }
    }
}

extension ConversationCard.State {
    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}
