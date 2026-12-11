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
/// Each recording's passages carry the version of its saved transcript, which `replace` moves on, as a
/// re-transcription does; `versions(of:)` answers as the saved JSON would.
private final class MemoryIndex: PassageIndexReading, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [IndexedPassage] = []
    private var saved: [String: Int] = [:]
    /// Moves on with every change, as `TranscriptStore.indexGeneration` does with every commit.
    private var generation: UInt64 = 0
    var complete = true
    let zone: TimeZone
    private(set) var mentionReads = 0
    /// The date scope of each mention read, in order.
    private(set) var mentionDays: [ClosedRange<String>?] = []

    init(zone: TimeZone = utc) { self.zone = zone }

    /// Add a recording's passages on one day, one per text, ten seconds apart, from ordinal `first`. The
    /// revision defaults to the one page a Keeper ID names (`P:P:1`), as Keeper saves it.
    func add(_ id: String, day: String, _ texts: [String], from first: Int = 0, revision: String? = nil) {
        let parts = id.split(separator: ":")
        let revision = revision ?? (parts.count == 5 ? "\(parts[3]):\(parts[3]):1" : nil)
        lock.withLock {
            generation += 1
            let version = "v\(saved[id, default: 1])"
            saved[id] = saved[id, default: 1]
            for (offset, text) in texts.enumerated() {
                let ordinal = first + offset
                rows.append(IndexedPassage(recordingID: id, ordinal: ordinal, startOffset: Double(ordinal) * 10,
                                           endOffset: Double(ordinal) * 10 + 9, day: day,
                                           date: noon(day).addingTimeInterval(Double(ordinal) * 10), text: text,
                                           hash: "\(id)#\(ordinal)#\(text)", sourceRevision: revision, version: version))
            }
        }
    }

    /// A re-transcription that changes one passage's words: the recording's version moves on.
    func replace(_ id: String, ordinal: Int, text: String) {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.recordingID == id && $0.ordinal == ordinal }) else { return }
            generation += 1
            rows[index].text = text
            rows[index].hash = "\(id)#\(ordinal)#\(text)"
            saved[id, default: 1] += 1
            for row in rows.indices where rows[row].recordingID == id { rows[row].version = "v\(saved[id, default: 1])" }
        }
    }

    /// Deletes a recording's passages, as a save that drops them would.
    func remove(_ id: String) {
        lock.withLock {
            generation += 1
            rows.removeAll { $0.recordingID == id }
            saved[id] = nil
        }
    }

    func timeZone() async -> TimeZone { zone }

    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        let wanted = Set(terms.flatMap(QueryTerms.words))
        let (all, generation) = lock.withLock { (rows, self.generation) }
        let scored = all
            .filter { days?.contains($0.day) ?? true }
            .map { ($0, Set(QueryTerms.words($0.text)).intersection(wanted).count) }
            .filter { $0.1 > 0 }
            .sorted { ($0.1, $0.0.day, $1.0.recordingID, -$0.0.ordinal) > ($1.1, $1.0.day, $0.0.recordingID, -$1.0.ordinal) }
        return IndexedPassageRead(passages: Array(scored.dropFirst(offset).prefix(limit).map(\.0)), complete: complete,
                                  generation: generation)
    }

    /// One passage holding the name's words in order, or a passage ending with its first words and the
    /// next starting with the rest.
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        lock.withLock {
            mentionReads += 1
            mentionDays.append(days)
        }
        let wanted = QueryTerms.words(name)
        let (all, generation) = lock.withLock { (rows, self.generation) }
        var found: [IndexedMention] = []
        for row in all where days?.contains(row.day) ?? true {
            let words = QueryTerms.words(row.text)
            guard words.count >= wanted.count, !wanted.isEmpty else { continue }
            if (0...(words.count - wanted.count)).contains(where: { Array(words[$0..<($0 + wanted.count)]) == wanted }) {
                found.append(IndexedMention(passages: [row]))
            }
        }
        for row in all {
            guard let next = all.first(where: { $0.recordingID == row.recordingID && $0.ordinal == row.ordinal + 1 }),
                  days.map({ $0.contains(row.day) || $0.contains(next.day) }) ?? true else { continue }
            for split in 1..<max(1, wanted.count) where QueryTerms.words(row.text).suffix(split) == wanted.prefix(split)
                && QueryTerms.words(next.text).prefix(wanted.count - split) == wanted.suffix(wanted.count - split) {
                found.append(IndexedMention(passages: [row, next]))
            }
        }
        return IndexedMentionRead(mentions: Array(found.prefix(limit)), complete: complete, generation: generation)
    }

    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        let (all, generation) = lock.withLock { (rows, self.generation) }
        let found = all.filter { $0.recordingID == id && ordinals.contains($0.ordinal) }
            .sorted { $0.ordinal < $1.ordinal }
        return IndexedPassageRead(passages: found, complete: complete, generation: generation)
    }

    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        lock.withLock { saved.filter { recordingIDs.contains($0.key) }.mapValues { "v\($0)" } }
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
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        let read = try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
        for passage in read.passages { base.replace(passage.recordingID, ordinal: passage.ordinal, text: "Re-transcribed words.") }
        return read
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        try await base.passages(ofRecording: id, ordinals: ordinals)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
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

/// Swift source with comments removed: `//` to the end of the line and `/* */` blocks, outside string
/// literals (multi-line literals included).
private func strippingComments(_ source: String) -> String {
    let characters = Array(source)
    var out = ""
    var index = 0
    var inString = false
    while index < characters.count {
        let character = characters[index]
        let next: Character? = index + 1 < characters.count ? characters[index + 1] : nil
        if inString {
            out.append(character)
            if character == "\\", let next {
                out.append(next)
                index += 2
                continue
            }
            if character == "\"" { inString = false }
            index += 1
        } else if character == "\"" {
            inString = true
            out.append(character)
            index += 1
        } else if character == "/", next == "/" {
            while index < characters.count, characters[index] != "\n" { index += 1 }
        } else if character == "/", next == "*" {
            index += 2
            while index < characters.count, !(characters[index] == "*" && index + 1 < characters.count && characters[index + 1] == "/") {
                index += 1
            }
            index += 2
            out.append(" ")
        } else {
            out.append(character)
            index += 1
        }
    }
    return out
}

/// The argument text of every call to `name(` in `code`, up to its closing parenthesis.
private func callArguments(of name: String, in code: String) -> [String] {
    var result: [String] = []
    var rest = code[...]
    while let range = rest.range(of: name + "(") {
        var depth = 1
        var cursor = range.upperBound
        while cursor < rest.endIndex, depth > 0 {
            if rest[cursor] == "(" { depth += 1 }
            if rest[cursor] == ")" { depth -= 1 }
            cursor = rest.index(after: cursor)
        }
        result.append(String(rest[range.upperBound..<rest.index(before: cursor)]))
        rest = rest[cursor...]
    }
    return result
}

@Test func theSourceScanHelpersSeeThroughComments() {
    let sample = """
        let a = "keep // this" // drop SourceCheck.filter(
        /* SourceCheck.filter(x) */ SourceCheck.filter(items.map { f($0) }, marks: marks, snapshots: s)
        """
    let code = strippingComments(sample)
    #expect(code.contains("keep // this"))
    #expect(callArguments(of: "SourceCheck.filter", in: code) == ["items.map { f($0) }, marks: marks, snapshots: s"])
}

/// §7 row 3a: retrieval filters through the 2b shared source check, not a check of its own. Its source
/// asks the marks nothing directly and calls `SourceCheck.filter` twice, each time with the snapshots
/// of the passages actually read (review round 1, F1), and it holds no network code. Comments are not
/// code: neither a commented-out call nor a forbidden word in a comment counts.
@Test func retrievalUsesTheSharedSourceCheckOnly() throws {
    let source = try String(contentsOf: packageRoot.appending(path: "Sources/PendantAssistant/Retrieval.swift"), encoding: .utf8)
    let code = strippingComments(source)
    let calls = callArguments(of: "SourceCheck.filter", in: code)
    #expect(calls.count == 2)
    for call in calls { #expect(call.contains("snapshots:"), "SourceCheck.filter without snapshots: \(call)") }
    for forbidden in ["privateRecordings(", "loadPrivateMarks", "PrivateMarkSet.isRecordingID", "covers(", "URLSession",
                      "URLRequest", "http"] {
        #expect(!code.contains(forbidden), "Retrieval.swift uses \(forbidden)")
    }
}

// MARK: Review round 1 (PR #53)

/// F3: more than one page of Private matches ranked above the one match that may be returned does not
/// hide it, and the result does not claim every match was Private.
@Test func manyPrivateMatchesAboveAGoodOneDoNotHideIt() async throws {
    let index = MemoryIndex()
    var hidden: Set<String> = []
    for page in 1...UInt32(PassageRetriever.candidateLimit + 1) {
        index.add(rid(page), day: "2026-11-29", ["Synthetic topaz garnet secret."])
        hidden.insert(rid(page))
    }
    index.add(rid(9_000), day: "2026-11-28", ["Synthetic topaz notes."])
    let result = try await retriever(index, marks: PrivateIDs(ids: hidden))
        .retrieve(RetrievalRequest(question: "topaz garnet", contextRadius: 0))
    #expect(result.passages.map(\.recordingID) == [rid(9_000)])
    #expect(result.privateMatchesLeftOut && !result.allMatchesPrivate)
}

/// F3: more than one page of matches far from the person's name ranked above one near it.
@Test func manyMatchesFarFromTheNameDoNotHideANearOne() async throws {
    let index = MemoryIndex()
    for page in 1...UInt32(PassageRetriever.candidateLimit + 1) {
        index.add(rid(page), day: "2026-11-29", ["Synthetic budget plan words."])
    }
    index.add(rid(9_000), day: "2026-11-28", ["Maria Lopez arrived.", "The synthetic budget was short."])
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "budget plan", person: "Maria Lopez",
                                                                      contextRadius: 0))
    #expect(result.passages.map { "\($0.recordingID)/\($0.ordinal)" } == ["\(rid(9_000))/1"])
}

/// F3: a limit above one page of candidates is honoured.
@Test func aLimitAboveOnePageIsHonoured() async throws {
    let index = MemoryIndex()
    for page in 1...UInt32(PassageRetriever.candidateLimit + 100) {
        index.add(rid(page), day: "2026-11-29", ["Synthetic opal words."])
    }
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "opal",
                                                                      limit: PassageRetriever.candidateLimit + 100,
                                                                      contextRadius: 0))
    #expect(result.passages.count == PassageRetriever.candidateLimit + 100)
}

/// F5: a match kept for being near the person's name is dropped when, by the time its context is read,
/// the name is no longer there (the recording was re-transcribed meanwhile).
@Test func aMatchWhoseMentionChangedMeanwhileIsDropped() async throws {
    let index = MentionRemovingIndex()
    index.base.add(rid(3), day: "2026-11-29", ["Then Maria Lopez joined.", "Filler.", "The synthetic budget was short."])
    let result = try await PassageRetriever(index: index, marks: PrivateIDs(ids: []), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "budget", person: "Maria Lopez", contextRadius: 0))
    #expect(result.excerpts.isEmpty)
}

/// F8 (a): a match whose day moved out of the date scope by the time its context is read adds no empty
/// excerpt.
@Test func aMatchWhoseDayMovedOutOfScopeAddsNoEmptyExcerpt() async throws {
    let index = DayMovingIndex()
    index.base.add(rid(4), day: "2026-11-29", ["The synthetic invoice is due."])
    let result = try await PassageRetriever(index: index, marks: PrivateIDs(ids: []), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "invoice", scope: .custom(from: "2026-11-29", through: "2026-11-29")))
    #expect(result.excerpts.isEmpty)
    #expect(result.excerpts.allSatisfy { !$0.passages.isEmpty })
}

/// F6: a follow-up ranks its own words first and fills the rest from earlier questions, so an earlier
/// topic cannot crowd it out.
@Test func aFollowUpRanksItsOwnWordsFirst() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["Maria said the synthetic lease renewal is fine."])
    index.add(rid(2), day: "2026-11-28", ["The synthetic deposit is due."])
    let request = RetrievalRequest(question: "And the deposit?", previousQuestions: ["What did Maria say about the lease?"],
                                   limit: 1, contextRadius: 0)
    let result = try await retriever(index).retrieve(request)
    #expect(result.passages.map(\.recordingID) == [rid(2)])
    var two = request
    two.limit = 2
    #expect(try await retriever(index).retrieve(two).passages.map(\.recordingID) == [rid(2), rid(1)])
}

/// F6: only the last two earlier questions add words.
@Test func onlyTheLastTwoEarlierQuestionsCount() {
    let terms = QueryTerms.terms(question: "And the deposit?", previous: ["Tell me about the garden.", "When is the dentist?",
                                                                          "What did Maria say about the lease?"])
    #expect(terms == ["deposit", "maria", "lease", "dentist"])
}

/// F7: stop words follow the question's language, so English content words that are Spanish stop words
/// (and the other way round) are kept.
@Test func stopWordsFollowTheQuestionsLanguage() {
    #expect(QueryTerms.terms(question: "What did my son say about the era when we won?") == ["son", "era", "won"])
    #expect(QueryTerms.terms(question: "Will the dice game be on the todo list?") == ["will", "dice", "game", "todo", "list"])
    #expect(QueryTerms.terms(question: "¿Qué dice todo el equipo sobre el contrato?") == ["equipo", "contrato"])
}

/// Codex r4882679441: a recording saved after the version check but before its context is read drops
/// its window. That match existed, so the result is not complete and does not say nothing matched, and
/// with a Private match beside it, it does not say every match was Private.
@Test func aWindowDroppedMeanwhileLeavesTheResultIncomplete() async throws {
    let index = MentionRemovingIndex()
    index.base.add(rid(8), day: "2026-11-29", ["Synthetic quartz words."])
    let result = try await PassageRetriever(index: index, marks: PrivateIDs(ids: []), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "quartz", contextRadius: 0))
    #expect(result.excerpts.isEmpty)
    #expect(!result.indexComplete)
    #expect(!result.nothingMatched && !result.allMatchesPrivate)

    let mixed = MentionRemovingIndex()
    mixed.base.add(rid(8), day: "2026-11-29", ["Synthetic quartz words."])
    mixed.base.add(rid(9), day: "2026-11-28", ["Synthetic quartz secret."])
    let both = try await PassageRetriever(index: mixed, marks: PrivateIDs(ids: [rid(9)]), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "quartz", contextRadius: 0))
    #expect(both.excerpts.isEmpty && both.privateMatchesLeftOut)
    #expect(!both.indexComplete)
    #expect(!both.allMatchesPrivate && !both.nothingMatched)
}

/// Codex r4882815995: in a recording that runs past midnight, a mention just before the date scope
/// still makes an in-scope match next to it count; only the match is returned. With no question words,
/// a mention outside the scope is not returned.
@Test func aMentionJustBeforeTheScopeStillCounts() async throws {
    let index = MemoryIndex()
    index.add(rid(5), day: "2026-11-28", ["Maria Lopez said goodnight."])
    index.add(rid(5), day: "2026-11-29", ["The synthetic budget is final."], from: 1)
    let scope = DateScope.custom(from: "2026-11-29", through: "2026-11-29")
    let result = try await retriever(index).retrieve(RetrievalRequest(question: "budget", scope: scope, person: "Maria Lopez",
                                                                      contextRadius: 0))
    #expect(result.passages.map { "\($0.recordingID)/\($0.ordinal)/\($0.day)" } == ["\(rid(5))/1/2026-11-29"])
    let wide = try await retriever(index).retrieve(RetrievalRequest(question: "budget", scope: scope, person: "Maria Lopez",
                                                                    contextRadius: 2))
    #expect(wide.passages.map(\.ordinal) == [1])
    let mentionsOnly = try await retriever(index).retrieve(RetrievalRequest(question: "what about", scope: scope,
                                                                            person: "Maria Lopez"))
    #expect(mentionsOnly.excerpts.isEmpty)
}

// MARK: Review round 2 (PR #53)

/// G1: with `limit` reached, matches left unread, and the kept match marked Private before the final
/// check, the result neither says nothing matched nor claims to be complete.
@Test func aMatchMarkedPrivateAtTheRecheckWithMoreUnreadIsNotNothing() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["Synthetic onyx one."])
    index.add(rid(2), day: "2026-11-28", ["Synthetic onyx two."])
    let marks = MarkAfterFirstCheck(id: rid(1))
    let result = try await PassageRetriever(index: index, marks: marks, now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "onyx", limit: 1, contextRadius: 0))
    #expect(result.excerpts.isEmpty && result.privateMatchesLeftOut)
    #expect(!result.nothingMatched)
    #expect(!result.allMatchesPrivate)
    #expect(!result.indexComplete)
}

/// G3: a save between two pages that shifts the order (here one recording's passages removed) makes
/// OFFSET skip a match. The result may not then claim every match was Private, nor be complete.
@Test func aChangeBetweenPagesIsNotAClaimOfAllPrivate() async throws {
    let index = ShiftingIndex()
    var hidden: Set<String> = []
    for page in 1...UInt32(PassageRetriever.candidateLimit) {
        index.base.add(rid(page), day: "2026-11-29", ["Synthetic topaz garnet secret."])
        hidden.insert(rid(page))
    }
    index.base.add(rid(9_000), day: "2026-11-28", ["Synthetic topaz notes."])
    let result = try await PassageRetriever(index: index, marks: PrivateIDs(ids: hidden), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "topaz garnet", contextRadius: 0))
    #expect(!result.allMatchesPrivate)
    #expect(!result.indexComplete)
}

/// F-a: no page reads past `maximumScanned`; the search then stops as not complete.
@Test func pagesNeverReadPastTheScanCap() async throws {
    let index = EndlessIndex()
    let result = try await PassageRetriever(index: index, marks: EveryRecordingPrivate(), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "slate", contextRadius: 0))
    let reads = index.reads
    #expect(reads.allSatisfy { $0.offset + $0.limit <= PassageRetriever.maximumScanned }, "\(reads)")
    #expect(reads.map { $0.offset + $0.limit }.max() == PassageRetriever.maximumScanned)
    #expect(!result.indexComplete && !result.allMatchesPrivate)
}

/// F-c: with no question words, the mentions themselves are the matches, so they are read in the date
/// scope; with question words they are read on every day (r4882815995).
@Test func aMentionsOnlyQuestionReadsMentionsInTheScope() async throws {
    let index = MemoryIndex()
    index.add(rid(5), day: "2026-11-29", ["Maria Lopez said the synthetic budget is final."])
    let scope = DateScope.custom(from: "2026-11-29", through: "2026-11-29")
    _ = try await retriever(index).retrieve(RetrievalRequest(question: "what about", scope: scope, person: "Maria Lopez"))
    _ = try await retriever(index).retrieve(RetrievalRequest(question: "budget", scope: scope, person: "Maria Lopez"))
    #expect(index.mentionDays == ["2026-11-29"..."2026-11-29", nil])
}

// MARK: Review round 3 (PR #53)

/// H1: a read that is not complete (the index not yet current, or a row left out as damaged) may have
/// held a public match, so with only Private matches read the result never claims every match was
/// Private. Empty-hits path: nothing was kept.
@Test func anIncompleteReadIsNotAClaimOfAllPrivate() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["Synthetic topaz secret."])
    index.complete = false
    let result = try await retriever(index, marks: PrivateIDs(ids: [rid(1)])).retrieve(RetrievalRequest(question: "topaz"))
    #expect(result.excerpts.isEmpty && result.privateMatchesLeftOut)
    #expect(!result.allMatchesPrivate && !result.nothingMatched && !result.indexComplete)
}

/// H1, the final check's path: the kept match is marked Private before the final check, after a read
/// that was not complete.
@Test func anIncompleteReadThenAPrivateRecheckIsNotAClaimOfAllPrivate() async throws {
    let index = MemoryIndex()
    index.add(rid(1), day: "2026-11-29", ["Synthetic onyx words."])
    index.complete = false
    let result = try await PassageRetriever(index: index, marks: MarkAfterFirstCheck(id: rid(1)), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "onyx"))
    #expect(result.excerpts.isEmpty && result.privateMatchesLeftOut)
    #expect(!result.allMatchesPrivate && !result.nothingMatched && !result.indexComplete)
}

/// H1: a mention read that is not complete (the store's candidate cap for a split name) may have missed
/// a mention that keeps a public match: both paths.
@Test func anIncompleteMentionReadIsNotAClaimOfAllPrivate() async throws {
    let index = IncompleteMentionsIndex()
    index.base.add(rid(5), day: "2026-11-29", ["Maria Lopez said the synthetic budget is final."])
    let request = RetrievalRequest(question: "budget", person: "Maria Lopez", contextRadius: 0)
    let empty = try await PassageRetriever(index: index, marks: PrivateIDs(ids: [rid(5)]), now: { noon("2026-11-30") })
        .retrieve(request)
    #expect(empty.excerpts.isEmpty && empty.privateMatchesLeftOut)
    #expect(!empty.allMatchesPrivate && !empty.indexComplete)
    let recheck = try await PassageRetriever(index: index, marks: MarkAfterFirstCheck(id: rid(5)), now: { noon("2026-11-30") })
        .retrieve(request)
    #expect(recheck.excerpts.isEmpty && recheck.privateMatchesLeftOut)
    #expect(!recheck.allMatchesPrivate && !recheck.indexComplete)
}

// MARK: Review round 3, mutation coverage (PR #53)

/// A source as Keeper checks it, from a page revision.
private func checkedSource(_ id: String, revision: String) -> TranscriptSource {
    TranscriptSource.checked(recordingID: id, audio: nil, revision: revision, span: nil, version: "v1")!
}

/// One archive page of the test device's session.
private func onePageRange(_ page: UInt32) -> RecordingRange {
    RecordingRange(device: "dev", session: 1, epoch: "e1", start: PagePosition(page: page, packet: 0),
                   end: PagePosition(page: page, packet: PagePosition.endOfPage))
}

private func emptyLibrary() -> AssistantLibrary {
    AssistantLibrary(support: FileManager.default.temporaryDirectory.appending(path: "retrieval-\(UUID().uuidString)",
                                                                               directoryHint: .isDirectory))
}

/// Kills M1 at the first check (`snapshots: nil` there). The index stored rid(10)'s passages with a
/// source running onto page 11, which is Private; looked up by ID, its saved transcript names page 10
/// only. The first check must judge the stored source, so rid(10) never takes the only place
/// (`limit` 1) and the public rid(20) is returned. In Keeper a looked-up source that differs from the
/// indexed one also differs in version, which `versions(of:)` drops right after; here the versions
/// agree, so only the snapshot keeps rid(10) out of the place.
@Test func theFirstCheckJudgesTheStoredSourceNotTheLookedUpOne() async throws {
    let index = MemoryIndex()
    index.add(rid(10), day: "2026-11-29", ["Synthetic quartz plan."], revision: "10:11:2")
    index.add(rid(20), day: "2026-11-28", ["Synthetic quartz notes."])
    let library = emptyLibrary()
    try library.setPrivate(true, range: onePageRange(11))
    let lookedUp = FixedTranscriptSources([rid(10): checkedSource(rid(10), revision: "10:10:1"),
                                           rid(20): checkedSource(rid(20), revision: "20:20:1")])
    let marks = StoredPrivacyMarks(library: library, transcripts: lookedUp, archive: ArchivePageIndex())
    let result = try await PassageRetriever(index: index, marks: marks, now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "quartz plan", limit: 1, contextRadius: 0))
    #expect(result.passages.map(\.recordingID) == [rid(20)])
    #expect(result.privateMatchesLeftOut)
}

/// Kills M1 at the final check (`snapshots: nil` there). After the version check, page 11 is marked
/// Private and a save lands whose index commit fails: the JSON now names page 10 only, while the index
/// still holds the text whose source runs onto page 11. The final check must judge the source of the
/// text it returns, so that text is left out; judged by the saved JSON it would leak.
@Test func theFinalCheckJudgesTheStoredSourceNotTheLookedUpOne() async throws {
    let library = emptyLibrary()
    let sources = SwitchingSources([rid(10): checkedSource(rid(10), revision: "10:11:2")])
    let index = SaveBeforeContextIndex(library: library, sources: sources, privatePage: 11,
                                       saved: [rid(10): checkedSource(rid(10), revision: "10:10:1")])
    index.base.add(rid(10), day: "2026-11-29", ["Synthetic quartz plan."], revision: "10:11:2")
    let marks = StoredPrivacyMarks(library: library, transcripts: sources, archive: ArchivePageIndex())
    let result = try await PassageRetriever(index: index, marks: marks, now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "quartz plan", contextRadius: 0))
    #expect(index.contextReads == 1)
    #expect(result.excerpts.isEmpty && result.privateMatchesLeftOut)
    #expect(!everything(in: result).contains("quartz plan."))
}

/// Kills M2 (two disagreeing reads of one recording trusted). The page read and the context read report
/// different stored sources for rid(1), each valid alone. Provenance that changed within one retrieval
/// is untrusted, so the recording is Private.
@Test func disagreeingStoredSourcesWithinOneRetrievalAreRefused() async throws {
    let index = SourceChangingIndex(contextRevision: "1:2:2")
    index.base.add(rid(1), day: "2026-11-29", ["Synthetic beryl words."], revision: "1:1:1")
    let marks = StoredPrivacyMarks(library: emptyLibrary(), transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
    let result = try await PassageRetriever(index: index, marks: marks, now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "beryl", contextRadius: 0))
    #expect(result.excerpts.isEmpty && result.privateMatchesLeftOut)
    #expect(!everything(in: result).contains("beryl words"))
}

/// Kills M4 (only the matches re-checked at the context read) and M5 at the hash branch (a dropped
/// window not marking the result incomplete). Only the mention passage's words differ at the context
/// read, with the same version and no index change, as damage at rest would show it. In Keeper a save
/// rewrites every passage of a recording under one new version, so the version check alone would catch
/// a save; this pins the hash check on the mention for the case a save cannot explain.
@Test func aMentionAloneDifferingAtTheContextReadDropsTheWindow() async throws {
    let index = MentionDamagingIndex()
    index.base.add(rid(3), day: "2026-11-29", ["Then Maria Lopez joined.", "Filler.", "The synthetic budget was short."])
    let result = try await PassageRetriever(index: index, marks: PrivateIDs(ids: []), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "budget", person: "Maria Lopez", contextRadius: 0))
    #expect(index.contextReads >= 1)
    #expect(result.excerpts.isEmpty && result.changedMatchesLeftOut)
    #expect(!result.indexComplete && !result.nothingMatched)
}

/// Kills M5 at the scope branch: a match whose day moved out of the scope at the context read, with no
/// index change between reads, still leaves the result incomplete.
@Test func aMatchMovedOutOfScopeWithoutAnIndexChangeIsIncomplete() async throws {
    let index = DayMovingIndex()
    index.base.add(rid(4), day: "2026-11-29", ["The synthetic invoice is due."])
    let result = try await PassageRetriever(index: index, marks: PrivateIDs(ids: []), now: { noon("2026-11-30") })
        .retrieve(RetrievalRequest(question: "invoice", scope: .custom(from: "2026-11-29", through: "2026-11-29")))
    #expect(result.excerpts.isEmpty && result.changedMatchesLeftOut)
    #expect(!result.indexComplete && !result.nothingMatched)
}

/// Saved transcripts' sources as looked up by ID, which a save can change.
private final class SwitchingSources: TranscriptSourceReader, @unchecked Sendable {
    private let lock = NSLock()
    private var current: [String: TranscriptSource]
    init(_ sources: [String: TranscriptSource]) { current = sources }
    func set(_ sources: [String: TranscriptSource]) { lock.withLock { current = sources } }
    func sources(of recordingIDs: Set<String>) async -> [String: TranscriptSource] {
        lock.withLock { current.filter { recordingIDs.contains($0.key) } }
    }
}

/// At the first context read, marks `privatePage` Private and saves `saved` as the JSON's sources, with
/// the index left as it was (its commit failed).
private final class SaveBeforeContextIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    let library: AssistantLibrary
    let sources: SwitchingSources
    let privatePage: UInt32
    let saved: [String: TranscriptSource]
    private let lock = NSLock()
    private var reads = 0
    var contextReads: Int { lock.withLock { reads } }
    init(library: AssistantLibrary, sources: SwitchingSources, privatePage: UInt32, saved: [String: TranscriptSource]) {
        self.library = library
        self.sources = sources
        self.privatePage = privatePage
        self.saved = saved
    }
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        let first = lock.withLock { () -> Bool in reads += 1; return reads == 1 }
        if first {
            try library.setPrivate(true, range: onePageRange(privatePage))
            sources.set(saved)
        }
        return try await base.passages(ofRecording: id, ordinals: ordinals)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
}

/// Reads context with every passage's stored source revision replaced, words and version unchanged.
private final class SourceChangingIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    let contextRevision: String
    init(contextRevision: String) { self.contextRevision = contextRevision }
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        var read = try await base.passages(ofRecording: id, ordinals: ordinals)
        read.passages = read.passages.map { var changed = $0; changed.sourceRevision = contextRevision; return changed }
        return read
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
}

/// Reads context with the mention passage (ordinal 0) holding other words and hash, its version and
/// every other passage unchanged, and the index itself untouched.
private final class MentionDamagingIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    private let lock = NSLock()
    private var reads = 0
    var contextReads: Int { lock.withLock { reads } }
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        lock.withLock { reads += 1 }
        var read = try await base.passages(ofRecording: id, ordinals: ordinals)
        read.passages = read.passages.map { passage in
            guard passage.ordinal == 0 else { return passage }
            var damaged = passage
            damaged.text = "Then someone joined."
            damaged.hash = "damaged#0"
            return damaged
        }
        return read
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
}

/// Mentions read as not complete, as the store reports past its split-name candidate cap.
private final class IncompleteMentionsIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        var read = try await base.mentions(of: name, days: days, limit: limit)
        read.complete = false
        return read
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        try await base.passages(ofRecording: id, ordinals: ordinals)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
}

/// Removes one Private recording's passages before the second page is read.
private final class ShiftingIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    private let lock = NSLock()
    private var pages = 0
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        let page = lock.withLock { () -> Int in pages += 1; return pages }
        if page == 2 { base.remove(rid(1)) }
        return try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        try await base.passages(ofRecording: id, ordinals: ordinals)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
}

/// Answers every page in full with new passages, and records what was asked.
private final class EndlessIndex: PassageIndexReading, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [(offset: Int, limit: Int)] = []
    var reads: [(offset: Int, limit: Int)] { lock.withLock { asked } }
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        lock.withLock { asked.append((offset, limit)) }
        let passages = (0..<limit).map { item -> IndexedPassage in
            let id = rid(UInt32(offset + item + 1))
            return IndexedPassage(recordingID: id, ordinal: 0, startOffset: 0, endOffset: 9, day: "2026-11-29",
                                  date: noon("2026-11-29"), text: "Synthetic slate.", hash: id, sourceRevision: nil,
                                  version: "v1")
        }
        return IndexedPassageRead(passages: passages, complete: true)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        IndexedMentionRead(mentions: [], complete: true)
    }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        IndexedPassageRead(passages: [], complete: true)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] {
        Dictionary(uniqueKeysWithValues: recordingIDs.map { ($0, "v1") })
    }
}

/// Removes the name from the mention passage when a match's context is first read.
private final class MentionRemovingIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    private let lock = NSLock()
    private var changed = false
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        let first = lock.withLock { () -> Bool in defer { changed = true }; return !changed }
        if first { base.replace(id, ordinal: 0, text: "Then someone joined.") }
        return try await base.passages(ofRecording: id, ordinals: ordinals)
    }
}

/// Reads every passage's context with its day moved to Nov 1, words and offsets unchanged.
private final class DayMovingIndex: PassageIndexReading, @unchecked Sendable {
    let base = MemoryIndex()
    func timeZone() async -> TimeZone { utc }
    func passages(matchingAny terms: [String], days: ClosedRange<String>?, offset: Int,
                  limit: Int) async throws -> IndexedPassageRead {
        try await base.passages(matchingAny: terms, days: days, offset: offset, limit: limit)
    }
    func mentions(of name: String, days: ClosedRange<String>?, limit: Int) async throws -> IndexedMentionRead {
        try await base.mentions(of: name, days: days, limit: limit)
    }
    func versions(of recordingIDs: Set<String>) async -> [String: String] { await base.versions(of: recordingIDs) }
    func passages(ofRecording id: String, ordinals: ClosedRange<Int>) async throws -> IndexedPassageRead {
        var read = try await base.passages(ofRecording: id, ordinals: ordinals)
        read.passages = read.passages.map { var moved = $0; moved.day = "2026-11-01"; return moved }
        return read
    }
}
