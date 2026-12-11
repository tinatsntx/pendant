import Foundation
@testable import PendantAssistant
import PendantModels
import Testing

// Phase 3a: retrieval for Ask (docs/keeper-ai-design.md §2.3, §7 row 3a). An in-memory passage index
// stands in for Keeper's `passage_fts` (the real index is tested in PendantTranscripts on macOS), and
// Private marks are the real stored marks (`StoredPrivacyMarks`) where a test is about privacy.
// Synthetic data only.

private let utc = TimeZone(identifier: "UTC")!

/// A Keeper-form recording ID on device "dev", session 1, epoch "e1", starting at `page`.
private func rid(_ page: UInt32) -> String { "dev:1:e1:\(page):0" }

private func noon(_ day: String) -> Date { ISO8601DateFormatter().date(from: day + "T12:00:00Z")! }

/// A passage index held in memory: words are ORed and scored by how many distinct question words a
/// passage holds (more first), then latest day first, as bm25 orders them closely enough for these tests.
private final class MemoryIndex: PassageIndexReading, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [IndexedPassage] = []
    var complete = true
    let zone: TimeZone
    private(set) var mentionReads = 0

    init(zone: TimeZone = utc) { self.zone = zone }

    /// Add a recording's passages on one day, one per text, ten seconds apart, from ordinal `first`.
    func add(_ id: String, day: String, _ texts: [String], from first: Int = 0, revision: String? = "r1") {
        lock.withLock {
            for (offset, text) in texts.enumerated() {
                let ordinal = first + offset
                rows.append(IndexedPassage(recordingID: id, ordinal: ordinal, startOffset: Double(ordinal) * 10,
                                           endOffset: Double(ordinal) * 10 + 9, day: day,
                                           date: noon(day).addingTimeInterval(Double(ordinal) * 10), text: text,
                                           hash: "\(id)#\(ordinal)#\(text)", sourceRevision: revision))
            }
        }
    }

    func replace(_ id: String, ordinal: Int, text: String) {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.recordingID == id && $0.ordinal == ordinal }) else { return }
            rows[index].text = text
            rows[index].hash = "\(id)#\(ordinal)#\(text)"
        }
    }

    func timeZone() async -> TimeZone { zone }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, limit: Int) async throws -> IndexedPassageRead {
        let wanted = Set(terms.flatMap(QueryTerms.words))
        let scored = lock.withLock { rows }
            .filter { days?.contains($0.day) ?? true }
            .map { ($0, Set(QueryTerms.words($0.text)).intersection(wanted).count) }
            .filter { $0.1 > 0 }
            .sorted { ($0.1, $0.0.day, -$0.0.ordinal) > ($1.1, $1.0.day, -$1.0.ordinal) }
        return IndexedPassageRead(passages: Array(scored.prefix(limit).map(\.0)), complete: complete)
    }

    func passages(mentioning phrase: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedPassageRead {
        lock.withLock { mentionReads += 1 }
        let wanted = QueryTerms.words(phrase)
        let found = lock.withLock { rows }.filter { row in
            guard days?.contains(row.day) ?? true else { return false }
            let words = QueryTerms.words(row.text)
            guard words.count >= wanted.count, !wanted.isEmpty else { return false }
            return (0...(words.count - wanted.count)).contains { Array(words[$0..<($0 + wanted.count)]) == wanted }
        }
        return IndexedPassageRead(passages: Array(found.prefix(limit)), complete: complete)
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        let found = lock.withLock { rows }.filter { $0.recordingID == id && ordinals.contains($0.ordinal) }
            .sorted { $0.ordinal < $1.ordinal }
        return IndexedPassageRead(passages: found, complete: complete)
    }
}

/// Marks that make the given recordings Private.
private struct PrivateIDs: PrivacyMarks {
    var ids: Set<String>
    func privateRecordings(among ids: Set<String>) async -> Set<String> { ids.intersection(self.ids) }
}

private func retriever(_ index: MemoryIndex, marks: any PrivacyMarks = PrivateIDs(ids: []),
                       today: String = "2026-11-30") -> PassageRetriever {
    let now = noon(today)
    return PassageRetriever(index: index, marks: marks, now: { now })
}

/// Stored Private marks over recordings each made of the first page of its ID, with a current archive
/// index in which that page spans noon of the given day.
private func storedMarks(_ recordings: [String: String]) -> (StoredPrivacyMarks, AssistantLibrary) {
    let support = FileManager.default.temporaryDirectory.appending(path: "retrieval-\(UUID().uuidString)", directoryHint: .isDirectory)
    let library = AssistantLibrary(support: support)
    var sources: [String: TranscriptSource] = [:]
    var pages: [ArchivePageClock.Page] = []
    for (id, day) in recordings {
        let range = RecordingRange(recordingID: id)!
        sources[id] = TranscriptSource(range: range, endKnown: true, span: nil)
        pages.append(ArchivePageClock.Page(device: range.device, session: range.session, epoch: range.epoch, page: range.start.page,
                                           span: DateInterval(start: noon(day), duration: 360)))
    }
    let archive = ArchivePageIndex()
    archive.publish(ArchivePageClock(pages: pages), from: archive.beginScan())
    return (StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources(sources), archive: archive), library)
}

/// Every string the result holds, so a test can check that no Private ID or text is among them.
private func everything(in result: RetrievalResult) -> String {
    String(describing: result)
}

// MARK: Query words

@Test func questionWordsDropEnglishAndSpanishStopWords() {
    #expect(QueryTerms.terms(question: "What did Maria say about the lease?") == ["maria", "lease"])
    #expect(QueryTerms.terms(question: "¿Qué dijo María sobre el contrato de mañana?") == ["maria", "contrato", "manana"])
    #expect(QueryTerms.terms(question: "Who's coming on the 5th? Room 4 or B") == ["coming", "5th", "room", "4"])
    #expect(QueryTerms.terms(question: "the and of a").isEmpty)
    #expect(QueryTerms.words("ÁRBOL Niño café") == ["arbol", "nino", "cafe"])
}

/// A follow-up's search builds on earlier questions, its own words first, then the latest earlier
/// question's, without repeats. Pure: no model call.
@Test func followUpsCarryEarlierQuestionWords() {
    let terms = QueryTerms.terms(question: "And the deposit?",
                                 previous: ["When is the dentist?", "What did Maria say about the lease?"])
    #expect(terms == ["deposit", "maria", "lease", "dentist"])
    #expect(QueryTerms.terms(question: "lease lease LEASE", previous: ["Lease?"]) == ["lease"])
    let many = (0..<50).map { "word\($0)" }.joined(separator: " ")
    #expect(QueryTerms.terms(question: many).count == QueryTerms.maximumTerms)
}

// MARK: Date scope

@Test func dateScopesNameTheirDays() throws {
    let chicago = TimeZone(identifier: "America/Chicago")!
    // 07:30Z is 01:30 on Nov 3 in Chicago (CST) and 21:30 on Nov 2 in Honolulu.
    let now = ISO8601DateFormatter().date(from: "2026-11-03T07:30:00Z")!
    #expect(try DateScope.today.days(now: now, timeZone: chicago) == "2026-11-03"..."2026-11-03")
    #expect(try DateScope.today.days(now: now, timeZone: TimeZone(identifier: "Pacific/Honolulu")!) == "2026-11-02"..."2026-11-02")
    // Across the clock change of Nov 1 (25-hour day): exactly 7 and 30 days.
    #expect(try DateScope.last7Days.days(now: now, timeZone: chicago) == "2026-10-28"..."2026-11-03")
    #expect(try DateScope.last30Days.days(now: now, timeZone: chicago) == "2026-10-05"..."2026-11-03")
    #expect(try DateScope.allDays.days(now: now, timeZone: chicago) == nil)
    #expect(try DateScope.custom(from: "2026-11-09", through: "2026-11-02").days(now: now, timeZone: chicago)
            == "2026-11-02"..."2026-11-09")
    #expect(throws: DateScope.Invalid.day("2026-02-30")) {
        try DateScope.custom(from: "2026-02-30", through: "2026-03-01").days(now: now, timeZone: chicago)
    }
    #expect(throws: DateScope.Invalid.day("11/02/2026")) {
        try DateScope.custom(from: "2026-11-01", through: "11/02/2026").days(now: now, timeZone: chicago)
    }
}

/// Exit criterion: a question over a synthetic 30-day library finds passages on two or more days, all
/// inside the last 30 days, and none from older days.
@Test func aThirtyDayQuestionFindsSeveralDaysInsideTheScope() async throws {
    let index = MemoryIndex()
    let first = noon("2026-09-01")
    for day in 0..<91 {
        let date = first.addingTimeInterval(Double(day) * 86_400)
        let name = String(ISO8601DateFormatter().string(from: date).prefix(10))
        let words = day % 9 == 0 ? "The synthetic lease renewal came up again." : "Synthetic weather small talk."
        index.add(rid(UInt32(day * 10)), day: name, ["Opening synthetic words.", words, "Closing synthetic words."])
    }
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "What did we say about the lease renewal?",
                                                                      scope: .last30Days))
    #expect(result.days == "2026-11-01"..."2026-11-30")
    let days = Set(result.passages.filter(\.isMatch).map(\.day))
    #expect(days.count >= 2)
    #expect(result.passages.allSatisfy { ("2026-11-01"..."2026-11-30").contains($0.day) })
    #expect(!result.allMatchesPrivate && !result.privateMatchesLeftOut && result.indexComplete)
    let all = try await retriever(index).retrieve(RetrievalRequest(question: "lease renewal", scope: .allDays, limit: 50))
    #expect(Set(all.passages.filter(\.isMatch).map(\.day)).count == 11)
    let today = try await retriever(index).retrieve(RetrievalRequest(question: "lease renewal", scope: .today))
    #expect(Set(today.passages.map(\.day)) == ["2026-11-30"])
    let before = try await retriever(index, today: "2026-11-29").retrieve(RetrievalRequest(question: "lease renewal",
                                                                                          scope: .today))
    #expect(before.excerpts.isEmpty && before.nothingMatched)
}

/// Neighbours outside the date scope are left out: a recording that runs past midnight contributes only
/// the passages on the scoped day.
@Test func contextStaysInsideTheDateScope() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["Synthetic late words.", "The synthetic invoice is due."])
    // The same recording's next passage starts after midnight.
    index.add(rid(1), day: "2026-11-30", ["Synthetic words after midnight."], from: 2)
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "invoice", scope: .custom(from: "2026-11-29",
                                                                                                         through: "2026-11-29")))
    #expect(result.passages.map(\.day) == ["2026-11-29", "2026-11-29"])
    let next = try await retriever(index).retrieve(RetrievalRequest(question: "invoice", scope: .today))
    #expect(next.excerpts.isEmpty)
}

// MARK: Person scope

/// "Near" a mention: in the same recording, at most `personRadius` (3) passages from a passage naming
/// the person. A match 3 away is kept, 4 away is not, and a mention in another recording does not count.
@Test func personScopeKeepsMatchesNearAMention() async throws {
    #expect(PassageRetriever.personRadius == 3)
    let index = MemoryIndex()
    index.add(rid(10), day: "2026-11-20", [
        "Synthetic budget talk.",           // 0: 4 before the mention
        "Synthetic budget numbers.",        // 1: 3 before
        "Filler words.", "More filler.",
        "Then María López joined.",         // 4: the mention
        "Filler again.", "Still filler.",
        "Synthetic budget review.",         // 7: 3 after
        "Synthetic budget wrap up.",        // 8: 4 after
    ])
    index.add(rid(20), day: "2026-11-21", ["Synthetic budget without the name."])
    index.add(rid(30), day: "2026-11-21", ["Maria Lopez said hello."])
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "budget", person: "Maria Lopez", contextRadius: 0))
    #expect(Set(result.passages.filter(\.isMatch).map { "\($0.recordingID)/\($0.ordinal)" })
            == ["\(rid(10))/1", "\(rid(10))/7"])
    // A one-word name works the same way, and a blank name is no scope.
    let first = try await retriever(index).retrieve(RetrievalRequest(question: "budget", person: "maría", contextRadius: 0))
    #expect(first.passages.count == 2)
    let blank = try await retriever(index).retrieve(RetrievalRequest(question: "budget", person: "  ", contextRadius: 0))
    #expect(blank.passages.count == 5)
    // With no question words, the person's mentions themselves.
    let mentions = try await retriever(index).retrieve(RetrievalRequest(question: "what about", person: "Maria Lopez",
                                                                        contextRadius: 0))
    #expect(Set(mentions.passages.map(\.recordingID)) == [rid(10), rid(30)])
    // The person scope respects the date scope.
    let scoped = try await retriever(index).retrieve(RetrievalRequest(question: "said hello", scope: .custom(
        from: "2026-11-20", through: "2026-11-20"), person: "Maria Lopez", contextRadius: 0))
    #expect(scoped.excerpts.isEmpty)
}

// MARK: Context and results

/// Each match adds its neighbours; overlapping windows of one recording merge into one excerpt, ordered
/// by its best match. Results carry offsets, day, hash and revision.
@Test func neighboursMergeAndResultsCarryCitationFields() async throws {
    let index = MemoryIndex()
    index.add(rid(5), day: "2026-11-25", ["p0", "Synthetic harbor one.", "p2", "Synthetic harbor two.", "p4", "p5", "p6",
                                          "p7", "Synthetic harbor harbor lighthouse.", "p9"], revision: "5:7:3")
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "harbor lighthouse", contextRadius: 1))
    #expect(result.excerpts.count == 2)
    #expect(result.excerpts[0].passages.map(\.ordinal) == [7, 8, 9])
    #expect(result.excerpts[1].passages.map(\.ordinal) == [0, 1, 2, 3, 4])
    #expect(result.excerpts[1].passages.map(\.isMatch) == [false, true, false, true, false])
    let match = result.excerpts[0].passages[1]
    #expect(match.recordingID == rid(5))
    #expect(match.startOffset == 80 && match.endOffset == 89)
    #expect(match.day == "2026-11-25")
    #expect(match.passageHash == "\(rid(5))#8#Synthetic harbor harbor lighthouse.")
    #expect(match.recordingRevision == "5:7:3")
    #expect(result.terms == ["harbor", "lighthouse"])
    // A limit counts matches, not neighbours.
    let one = try await retriever(index).retrieve(RetrievalRequest(question: "harbor lighthouse", limit: 1, contextRadius: 2))
    #expect(one.passages.map(\.ordinal) == [6, 7, 8, 9])
}

@Test func windowsMergeWhenTheyTouch() {
    func hit(_ id: String, _ ordinal: Int) -> IndexedPassage {
        IndexedPassage(recordingID: id, ordinal: ordinal, startOffset: 0, endOffset: 0, day: "2026-11-01", date: Date(),
                       text: "", hash: "", sourceRevision: nil)
    }
    // 10 and 14 with radius 1 leave a gap (9...11, 13...15); 12 then joins both.
    let windows = PassageRetriever.windows(for: [hit("a", 10), hit("b", 10), hit("a", 14), hit("a", 12), hit("a", 0)], radius: 1)
    #expect(windows.map(\.recordingID) == ["a", "b", "a"])
    #expect(windows.map(\.ordinals) == [9...15, 9...11, 0...1])
    #expect(Set(windows[0].matches.map(\.ordinal)) == [10, 12, 14])
}

/// A match whose passage changed between the search and the context read (a save in between) is
/// dropped rather than returned with words it no longer has.
@Test func aMatchThatChangedMeanwhileIsDropped() async throws {
    let index = ChangingIndex()
    index.base.add(rid(7), day: "2026-11-29", ["Synthetic orchard words.", "Other words."])
    let result = try await retriever(index.base).retrieve(RetrievalRequest(question: "orchard"))
    #expect(result.excerpts.count == 1)
    let changed = try await PassageRetriever(index: index, marks: PrivateIDs(ids: []), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "orchard"))
    #expect(changed.excerpts.isEmpty)
}

/// Replaces the matched passage's words after the search, before the context read.
private final class ChangingIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, limit: Int) async throws -> IndexedPassageRead {
        let read = try await base.passages(matchingAny: terms, days: days, limit: limit)
        for passage in read.passages { base.replace(passage.recordingID, ordinal: passage.ordinal, text: "Re-transcribed words.") }
        return read
    }
    func passages(mentioning phrase: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(mentioning: phrase, days: days, limit: limit)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        try await base.passages(ofRecording: id, ordinals: ordinals)
    }
}

@Test func anIncompleteIndexIsReported() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["Synthetic quarry words."])
    index.complete = false
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "quarry"))
    #expect(!result.indexComplete)
    #expect(result.excerpts.count == 1)
    let none = try await retriever(index).retrieve(RetrievalRequest(question: "nothing here matches zebra"))
    #expect(!none.indexComplete && none.nothingMatched)
}

@Test func aQuestionWithNoWordsSearchesNothing() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["The and of."])
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "What is the?"))
    #expect(result.terms.isEmpty && result.nothingMatched)
}

// MARK: Private

/// Exit criterion: a question whose only matches are in a Private recording returns nothing, says all
/// matches were Private, and holds no Private text or ID. Marks are the stored ones (phase 2b).
@Test func onlyPrivateRecordingMatchesReturnNothingButTheFlag() async throws {
    let index = MemoryIndex()
    index.add(rid(40), day: "2026-11-28", ["The synthetic sapphire plan is secret."])
    index.add(rid(50), day: "2026-11-28", ["Unrelated synthetic words."])
    let (marks, library) = storedMarks([rid(40): "2026-11-28", rid(50): "2026-11-28"])
    try library.setPrivate(true, recording: rid(40))
    let result = try await retriever(index, marks: marks).retrieve(RetrievalRequest(question: "sapphire plan"))
    #expect(result.excerpts.isEmpty)
    #expect(result.allMatchesPrivate && result.privateMatchesLeftOut && !result.nothingMatched)
    #expect(!everything(in: result).contains(rid(40)))
    #expect(!everything(in: result).contains("sapphire plan is"))
    // Not Private any more: found.
    try library.setPrivate(false, recording: rid(40))
    let open = try await retriever(index, marks: marks).retrieve(RetrievalRequest(question: "sapphire plan"))
    #expect(open.passages.map(\.recordingID) == [rid(40)])
}

/// The same for a Private day.
@Test func onlyPrivateDayMatchesReturnNothingButTheFlag() async throws {
    let index = MemoryIndex()
    index.add(rid(60), day: "2026-11-27", ["The synthetic emerald plan is secret."])
    index.add(rid(70), day: "2026-11-26", ["The emerald colour of synthetic paint."])
    let (marks, library) = storedMarks([rid(60): "2026-11-27", rid(70): "2026-11-26"])
    try library.setPrivate(true, day: "2026-11-27", timeZone: utc)
    let result = try await retriever(index, marks: marks).retrieve(RetrievalRequest(question: "emerald plan", scope: .custom(
        from: "2026-11-27", through: "2026-11-27")))
    #expect(result.excerpts.isEmpty && result.allMatchesPrivate)
    #expect(!everything(in: result).contains(rid(60)))
    #expect(!everything(in: result).contains("emerald plan is"))
    // Over every day, the other day's match is returned and the Private one is still left out.
    let all = try await retriever(index, marks: marks).retrieve(RetrievalRequest(question: "emerald plan"))
    #expect(all.passages.map(\.recordingID) == [rid(70)])
    #expect(all.privateMatchesLeftOut && !all.allMatchesPrivate)
    #expect(!everything(in: all).contains(rid(60)))
}

/// The same for a source Keeper cannot judge: an ID that is not in Keeper's form counts as Private.
@Test func unknownSourceMatchesReturnNothingButTheFlag() async throws {
    let index = MemoryIndex()
    index.add("synthetic-unknown-source", day: "2026-11-29", ["The synthetic ruby plan."])
    let (marks, _) = storedMarks([:])
    let result = try await retriever(index, marks: marks).retrieve(RetrievalRequest(question: "ruby plan"))
    #expect(result.excerpts.isEmpty && result.allMatchesPrivate)
    #expect(!everything(in: result).contains("synthetic-unknown-source"))
    #expect(!everything(in: result).contains("ruby plan."))
    let simple = try await retriever(index).retrieve(RetrievalRequest(question: "ruby plan"))
    #expect(simple.allMatchesPrivate)
}

/// Private matches never use up the limit: the best match is Private, and the next one is returned.
@Test func privateMatchesDoNotUseUpTheLimit() async throws {
    let index = MemoryIndex()
    index.add(rid(80), day: "2026-11-29", ["Synthetic topaz topaz garnet meeting."])
    index.add(rid(90), day: "2026-11-28", ["Synthetic topaz notes."])
    let result = try await retriever(index, marks: PrivateIDs(ids: [rid(80)]))
        .retrieve(RetrievalRequest(question: "topaz garnet", limit: 1, contextRadius: 0))
    #expect(result.passages.map(\.recordingID) == [rid(90)])
    #expect(result.privateMatchesLeftOut && !result.allMatchesPrivate)
}

/// A recording marked Private between the search and the return is left out by the second call to the
/// same shared check.
@Test func aRecordingMarkedPrivateMeanwhileIsLeftOut() async throws {
    let index = MemoryIndex()
    index.add(rid(100), day: "2026-11-29", ["Synthetic onyx words."])
    let marks = MarkAfterFirstCheck(id: rid(100))
    let result = try await PassageRetriever(index: index, marks: marks, now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "onyx"))
    #expect(result.excerpts.isEmpty && result.allMatchesPrivate)
    #expect(marks.calls == 2)
}

private final class MarkAfterFirstCheck: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    let id: String
    init(id: String) { self.id = id }
    var calls: Int { lock.withLock { count } }
    func privateRecordings(among ids: Set<String>) async -> Set<String> {
        lock.withLock {
            count += 1
            return count > 1 ? ids.intersection([id]) : []
        }
    }
}

/// While the marks cannot judge recordings (the archive is still being checked), matches left out say so.
@Test func marksThatCannotJudgeSayWhy() async throws {
    let index = MemoryIndex()
    index.add(rid(110), day: "2026-11-29", ["Synthetic jade words."])
    let result = try await retriever(index, marks: StillChecking()).retrieve(RetrievalRequest(question: "jade"))
    #expect(result.allMatchesPrivate)
    #expect(result.marksUnavailable == StoredPrivacyMarks.stillChecking)
    let clear = try await retriever(index).retrieve(RetrievalRequest(question: "jade"))
    #expect(clear.marksUnavailable == nil)
}

private struct StillChecking: PrivacyMarks {
    func privateRecordings(among ids: Set<String>) async -> Set<String> { ids }
    func unavailable() async -> String? { StoredPrivacyMarks.stillChecking }
}

// MARK: Source checks

private let packageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// §7 row 3a: retrieval filters through the 2b shared source check, not a check of its own. Its source
/// asks the marks nothing directly and calls `SourceCheck.filter`, and it holds no network code.
@Test func retrievalUsesTheSharedSourceCheckOnly() throws {
    let source = try String(contentsOf: packageRoot.appending(path: "Sources/PendantAssistant/Retrieval.swift"), encoding: .utf8)
    let code = source.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    #expect(code.components(separatedBy: "SourceCheck.filter(").count - 1 == 2)
    for forbidden in ["privateRecordings(", "loadPrivateMarks", "PrivateMarkSet.isRecordingID", "covers(", "URLSession",
                      "URLRequest", "http"] {
        #expect(!code.contains(forbidden), "Retrieval.swift uses \(forbidden)")
    }
}
