import Foundation
import PendantAssistant
import PendantModels
@testable import PendantTranscripts
import Testing

// Phase 3a, review F8 (c): retrieval run end to end over a real `TranscriptStore` and its SQLite FTS5
// passage index, with the real stored Private marks reading sources from the same store, as Keeper
// wires them (`KeeperPassageIndex`, `KeeperTranscriptSources`). Synthetic words only.

/// The store's passage reads as the retriever sees them: the test copy of Keeper's `KeeperPassageIndex`.
private struct StorePassageIndex: PassageIndexReading {
    let store: TranscriptStore

    func timeZone() async -> TimeZone { await store.timeZone }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(matchingAny: terms, days: days, offset: offset, limit: limit))
    }

    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        let read = try await store.mentions(of: name, days: days, limit: limit)
        return IndexedMentionRead(mentions: read.mentions.map { IndexedMention(passages: $0.passages.map(Self.passage)) },
                                  complete: read.complete, generation: read.generation)
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        Self.read(try await store.passages(ofRecording: id, ordinals: ordinals))
    }

    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        await store.versions(of: recordingIDs)
    }

    static func read(_ results: TranscriptPassageResults) -> IndexedPassageRead {
        IndexedPassageRead(passages: results.passages.map(passage), complete: results.complete, generation: results.generation)
    }

    /// A passage with the provenance the index stored with it, which retrieval's source check judges.
    static func passage(_ passage: TranscriptPassage) -> IndexedPassage {
        IndexedPassage(recordingID: passage.recordingID, ordinal: passage.ordinal, startOffset: passage.startOffset,
                       endOffset: passage.endOffset, day: passage.day, date: passage.date, text: passage.text, hash: passage.hash,
                       sourceRevision: passage.sourceRevision, version: passage.version, span: passage.span)
    }
}

/// Each recording's source as its saved JSON says now: the test copy of Keeper's `KeeperTranscriptSources`.
private struct StoreSources: TranscriptSourceReader {
    let store: TranscriptStore

    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        var result: [String: TranscriptSource] = [:]
        for id in recordingIDs {
            guard let snapshot = try? await store.snapshot(for: id) else { continue }
            let transcript = snapshot.transcript
            result[id] = TranscriptSource.checked(recordingID: id, audio: nil, revision: transcript.sourceRevision?.revision,
                                                  span: transcript.coveredSpan, version: snapshot.version,
                                                  untrusted: transcript.recordingID != id)
        }
        return result
    }
}

private func page(_ number: UInt32) -> String { "dev:1:e1:\(number):0" }

private func noonOn(_ day: String) -> Date { faultDate(day + "T12:00:00Z") }

/// A recording on one archive page, with that page's source revision.
private func onePage(_ number: UInt32, on day: String, _ texts: [String]) -> (Transcript, RecordingRevision) {
    let segments = texts.enumerated().map {
        TranscriptSegment(startOffset: TimeInterval($0.offset * 10), endOffset: TimeInterval($0.offset * 10 + 8), text: $0.element)
    }
    let transcript = Transcript(recordingID: page(number), recordingStart: noonOn(day), segments: segments, engine: .speechAnalyzer,
                                localeIdentifier: "en_US")
    return (transcript, RecordingRevision(start: noonOn(day), duration: 300, revision: "\(number):\(number):1"))
}

private func pageRange(_ number: UInt32) -> RecordingRange {
    RecordingRange(device: "dev", session: 1, epoch: "e1", start: PagePosition(page: number, packet: 0),
                   end: PagePosition(page: number, packet: PagePosition.endOfPage))
}

/// A store, Assistant Library and archive index in fresh folders, and the retriever over them.
private struct World {
    let folder: URL
    let store: TranscriptStore
    let library: AssistantLibrary
    let archive = ArchivePageIndex()

    init() throws {
        folder = try temporaryDirectory()
        store = try TranscriptStore(directory: folder.appending(path: "transcripts"), timeZone: .gmt)
        library = AssistantLibrary(support: folder.appending(path: "support", directoryHint: .isDirectory))
    }

    func save(_ number: UInt32, on day: String, _ texts: [String]) async throws {
        let (transcript, revision) = onePage(number, on: day, texts)
        try await store.save(transcript, sourceRevision: revision, wallClockAt: nil)
    }

    /// The archive's page clock, each page spanning five minutes from noon of its day.
    func publishPages(_ pages: [UInt32: String]) {
        let clock = ArchivePageClock(pages: pages.map {
            ArchivePageClock.Page(device: "dev", session: 1, epoch: "e1", page: $0.key,
                                  span: DateInterval(start: noonOn($0.value), duration: 300))
        })
        archive.publish(clock, from: archive.beginScan())
    }

    func retriever(today: String = "2026-11-30") -> PassageRetriever {
        let marks = StoredPrivacyMarks(library: library, transcripts: StoreSources(store: store), archive: archive)
        let now = noonOn(today)
        return PassageRetriever(index: StorePassageIndex(store: store), marks: marks, now: { now })
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

private func allText(_ result: RetrievalResult) -> String { String(describing: result) }

// MARK: Review F1: privacy follows the version behind the returned text

/// Review F1: a save whose index commit runs out of space leaves the old words (V1) in the index while
/// the JSON holds V2; with no room to rebuild, the index is read in place. V1 covered page 12, which is
/// Private; V2 covers page 10 only. The source check must judge the text it returns, so V1's words never
/// come back, whatever V2's source says.
@Test func textFromAnOlderVersionIsJudgedByThatVersion() async throws {
    let world = try World()
    defer { world.remove() }
    let older = Transcript(recordingID: page(10), recordingStart: noonOn("2026-11-28"),
                           segments: [TranscriptSegment(startOffset: 0, endOffset: 8, text: "Synthetic harbor plans by the hidden cove.")],
                           engine: .speechAnalyzer, localeIdentifier: "en_US")
    try await world.store.save(older, sourceRevision: RecordingRevision(start: noonOn("2026-11-28"), duration: 900, revision: "10:12:3"),
                               wallClockAt: nil)
    try world.library.setPrivate(true, range: pageRange(12))

    let newer = Transcript(recordingID: page(10), recordingStart: noonOn("2026-11-28"),
                           segments: [TranscriptSegment(startOffset: 0, endOffset: 8, text: "Synthetic harbor plans.")],
                           engine: .speechAnalyzer, localeIdentifier: "en_US")
    await world.store.setCheckpoint { if $0 == "save.index.commit" { throw CocoaError(.fileWriteOutOfSpace) } }
    await #expect(throws: CocoaError.self) {
        try await world.store.save(newer, sourceRevision: RecordingRevision(start: noonOn("2026-11-28"), duration: 300,
                                                                            revision: "10:10:1"),
                                       wallClockAt: nil)
    }
    await world.store.setCheckpoint { _ in }
    await world.store.setFreeSpace { 1_024 }
    let saved = try #require(try await world.store.snapshot(for: page(10))).transcript
    #expect(saved.segments.map(\.text) == ["Synthetic harbor plans."] && saved.sourceRevision?.revision == "10:10:1")

    let result = try await world.retriever().retrieve(RetrievalRequest(question: "harbor plans"))
    #expect(!allText(result).contains("hidden cove"), "V1's words came back: \(result.passages.map(\.text))")
    #expect(!result.indexComplete)
}

// MARK: Review F3: Private and out-of-scope matches do not use up the search

/// Review F3: more than `candidateLimit` Private matches that rank above the one allowed match do not
/// hide it.
@Test func moreThanACandidatePageOfPrivateMatchesDoNotHideAGoodOne() async throws {
    let world = try World()
    defer { world.remove() }
    let count = PassageRetriever.candidateLimit + 20
    try await world.save(20, on: "2026-11-28", Array(repeating: "Harbor harbor.", count: count))
    try await world.save(30, on: "2026-11-29", ["The synthetic meeting by the harbor is at noon, with more words around it."])
    try world.library.setPrivate(true, range: pageRange(20))
    let result = try await world.retriever().retrieve(RetrievalRequest(question: "harbor", contextRadius: 0))
    #expect(result.passages.map(\.recordingID) == [page(30)])
    #expect(result.privateMatchesLeftOut && !result.allMatchesPrivate)
    #expect(!allText(result).contains(page(20)))
}

/// Review F3: more than `candidateLimit` matches far from the named person, ranked first, do not hide a
/// match next to the name.
@Test func moreThanACandidatePageOfMatchesAwayFromThePersonDoNotHideANearOne() async throws {
    let world = try World()
    defer { world.remove() }
    try await world.save(40, on: "2026-11-28", Array(repeating: "Harbor harbor.", count: PassageRetriever.candidateLimit + 20))
    try await world.save(50, on: "2026-11-29", ["Synthetic Maria Lopez called.", "The synthetic harbor meeting moved to noon today."])
    let result = try await world.retriever().retrieve(RetrievalRequest(question: "harbor", person: "Maria Lopez", contextRadius: 0))
    #expect(result.passages.map(\.recordingID) == [page(50)])
}

// MARK: Review F4: a name split across two passages

/// Review F4: "Maria" ending one passage and "Lopez" starting the next is a mention of Maria Lopez.
@Test func aNameSplitAcrossTwoPassagesIsAMention() async throws {
    let world = try World()
    defer { world.remove() }
    try await world.save(60, on: "2026-11-28", ["We met synthetic Maria", "Lopez at the harbor office.", "Unrelated synthetic words."])
    try await world.save(70, on: "2026-11-28", ["Maria said the harbor is closed.", "Synthetic Lopez words."])
    let result = try await world.retriever().retrieve(RetrievalRequest(question: "harbor", person: "Maria Lopez", contextRadius: 0))
    #expect(result.passages.map(\.recordingID) == [page(60)], "\(result.passages.map(\.text))")
}

// MARK: Scopes and Private marks, end to end

/// A date scope keeps matches on its days only; the person scope keeps matches near the name.
@Test func dateAndPersonScopesOverTheRealIndex() async throws {
    let world = try World()
    defer { world.remove() }
    try await world.save(80, on: "2026-11-30", ["The synthetic garnet ledger is due."])
    try await world.save(81, on: "2026-10-01", ["An old synthetic garnet ledger."])
    try await world.save(82, on: "2026-11-29", ["Synthetic Ana Ruiz brought the garnet ledger."])
    let today = try await world.retriever().retrieve(RetrievalRequest(question: "garnet ledger", scope: .today, contextRadius: 0))
    #expect(today.passages.map(\.recordingID) == [page(80)])
    let month = try await world.retriever().retrieve(RetrievalRequest(question: "garnet ledger", scope: .last30Days, contextRadius: 0))
    #expect(Set(month.passages.map(\.recordingID)) == [page(80), page(82)])
    let all = try await world.retriever().retrieve(RetrievalRequest(question: "garnet ledger", contextRadius: 0))
    #expect(Set(all.passages.map(\.recordingID)) == [page(80), page(81), page(82)])
    let person = try await world.retriever().retrieve(RetrievalRequest(question: "garnet ledger", person: "Ana Ruiz", contextRadius: 0))
    #expect(person.passages.map(\.recordingID) == [page(82)])
    #expect(all.indexComplete && !all.privateMatchesLeftOut)
}

/// A Private recording and a Private day are left out over the real index and marks; only matches
/// there means nothing returned and the flag.
@Test func privateRecordingsAndDaysOverTheRealIndex() async throws {
    let world = try World()
    defer { world.remove() }
    try await world.save(90, on: "2026-11-28", ["The synthetic topaz plan is secret."])
    try await world.save(91, on: "2026-11-27", ["The synthetic topaz plan for the day."])
    try await world.save(92, on: "2026-11-26", ["Synthetic topaz paint."])
    world.publishPages([90: "2026-11-28", 91: "2026-11-27", 92: "2026-11-26"])
    try world.library.setPrivate(true, range: pageRange(90))
    try world.library.setPrivate(true, day: "2026-11-27", timeZone: .gmt)
    let all = try await world.retriever().retrieve(RetrievalRequest(question: "topaz plan", contextRadius: 0))
    #expect(all.passages.map(\.recordingID) == [page(92)])
    #expect(all.privateMatchesLeftOut && !all.allMatchesPrivate)
    let only = try await world.retriever().retrieve(RetrievalRequest(question: "topaz plan", scope: .custom(
        from: "2026-11-27", through: "2026-11-28"), contextRadius: 0))
    #expect(only.excerpts.isEmpty && only.allMatchesPrivate)
    for hidden in [page(90), page(91), "is secret", "for the day"] { #expect(!allText(all).contains(hidden) && !allText(only).contains(hidden)) }
}

// MARK: Review round 2 (PR #53)

/// G2: a saved transcript whose source revision is the empty string (damaged at rest: saving and
/// decoding accept it) is untrusted by Keeper's own check, so Private. Retrieval must refuse it too:
/// the index must not read the empty revision back as "no revision", a trusted older transcript.
@Test func anEmptySourceRevisionIsRefusedLikeKeepersCheck() async throws {
    let world = try World()
    defer { world.remove() }
    let (transcript, _) = onePage(14, on: "2026-11-28", ["The synthetic amber ledger."])
    try await world.store.save(transcript, sourceRevision: RecordingRevision(start: noonOn("2026-11-28"), duration: 300,
                                                                             revision: ""), wallClockAt: nil)
    let keeper = StoredPrivacyMarks(library: world.library, transcripts: StoreSources(store: world.store), archive: world.archive)
    #expect(await keeper.privateRecordings(among: [page(14)]) == [page(14)])
    let result = try await world.retriever().retrieve(RetrievalRequest(question: "amber ledger", contextRadius: 0))
    #expect(result.excerpts.isEmpty && result.allMatchesPrivate)
    #expect(!allText(result).contains("synthetic amber"))
}

// MARK: Review round 3 (PR #53)

/// H1: a public match whose row is damaged at rest is left out of the read, which says it is not
/// complete. With only a Private match read, the result must not claim every match was Private.
@Test func aDamagedPublicRowIsNotAClaimOfAllPrivate() async throws {
    let world = try World()
    defer { world.remove() }
    try await world.save(30, on: "2026-11-28", ["The synthetic topaz plan is secret."])
    try await world.save(31, on: "2026-11-27", ["Synthetic topaz notes."])
    world.publishPages([30: "2026-11-28", 31: "2026-11-27"])
    try world.library.setPrivate(true, range: pageRange(30))
    let db = try SQLiteDatabase(url: world.folder.appending(path: "transcripts/transcript-search.sqlite3"), create: false)
    try db.execute("UPDATE passages SET start_offset = 'damaged' WHERE recording_id = ?", [page(31)])
    let result = try await world.retriever().retrieve(RetrievalRequest(question: "topaz", contextRadius: 0))
    #expect(result.excerpts.isEmpty && result.privateMatchesLeftOut)
    #expect(!result.allMatchesPrivate && !result.nothingMatched && !result.indexComplete)
    #expect(!allText(result).contains("is secret"))
}
