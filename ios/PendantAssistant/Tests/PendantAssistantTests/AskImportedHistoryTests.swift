import Foundation
@testable import PendantAssistant
import PendantModels
import PendantModelsTesting
import Testing

// Phase 6a-4 (docs/keeper-ai-design.md §23): on-device Ask over imported Limitless history. An in-memory history
// stands in for Keeper's one lazy history store, with switchable availability, revisions, slow reads and edits; marks
// carry Private day stretches. The real router runs every request, with a cloud model and a Mac model first on Ask's
// route and every switch open. Synthetic data only.

private let entryA = ImportedHistorySource.prefix + String(repeating: "a1", count: 32)
private let entryB = ImportedHistorySource.prefix + String(repeating: "b2", count: 32)
private let utc = TimeZone(identifier: "UTC")!
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

private func at(_ iso: String) -> Date { ISO8601DateFormatter().date(from: iso)! }
private func dayStretch(_ day: String, in zone: TimeZone = utc) -> DateInterval { PrivateDayMark.interval(of: day, in: zone)! }

/// A synthetic stand-in for `HistoryIdentifiers.segmentHash`: changes whenever the text does.
private func hashOf(_ entry: String, _ ordinal: Int, _ text: String) -> String { "\(entry.suffix(6))#\(ordinal)#\(text)" }

/// Imported history held in memory. Reads honour the phrase (its words in order), the interval and the limit, in the
/// order entries were added. `changeOnAvailabilityCall` moves the revision on that call, as an import ending meanwhile.
final class MemoryImportedHistory: ImportedHistoryReading, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [ImportedSegment] = []
    private var state: ImportedHistoryAvailability = .ready(revision: 1)
    private var calls = 0
    private var changeOn: Int?
    private var delay: Duration?
    private var fails = false
    private var reads: [(phrase: String, interval: DateInterval?)] = []
    private var entryReads = 0

    /// An entry of `texts`, one segment a minute from `start`, each 50 seconds long.
    func add(_ entry: String, start: Date, end: Date? = nil, _ texts: [String], speaker: String? = nil) {
        lock.withLock {
            let entryEnd = end ?? start.addingTimeInterval(Double(texts.count) * 60)
            for (ordinal, text) in texts.enumerated() {
                let begins = start.addingTimeInterval(Double(ordinal) * 60)
                rows.append(ImportedSegment(entryID: entry, ordinal: ordinal, segmentHash: hashOf(entry, ordinal, text), text: text,
                                            speaker: speaker, entryStart: start, entryEnd: entryEnd, start: begins,
                                            end: begins.addingTimeInterval(50)))
            }
        }
    }

    /// A segment as given, for damaged or malformed rows.
    func addRaw(_ segment: ImportedSegment) { lock.withLock { rows.append(segment) } }

    /// A re-import that changed one segment's words: its hash and the revision move on.
    func replace(_ entry: String, ordinal: Int, text: String) {
        lock.withLock {
            guard let index = rows.firstIndex(where: { $0.entryID == entry && $0.ordinal == ordinal }) else { return }
            rows[index].text = text
            rows[index].segmentHash = hashOf(entry, ordinal, text)
            bump()
        }
    }

    /// A re-import without the entry.
    func remove(_ entry: String) {
        lock.withLock {
            rows.removeAll { $0.entryID == entry }
            bump()
        }
    }

    func set(_ availability: ImportedHistoryAvailability) { lock.withLock { state = availability } }
    func changeOnAvailabilityCall(_ call: Int?) { lock.withLock { calls = 0; changeOn = call } }
    func setDelay(_ duration: Duration?) { lock.withLock { delay = duration } }
    func setFails(_ failing: Bool) { lock.withLock { fails = failing } }
    var phraseReads: [(phrase: String, interval: DateInterval?)] { lock.withLock { reads } }
    var entryReadCount: Int { lock.withLock { entryReads } }

    private func bump() {
        if case .ready(let revision) = state { state = .ready(revision: revision + 1) }
    }

    func availability() async -> ImportedHistoryAvailability {
        lock.withLock {
            calls += 1
            if let changeOn, calls == changeOn { bump() }
            return state
        }
    }

    func segments(matching phrase: String, startingIn interval: DateInterval?, entryIDs: Set<String>?, limit: Int) async throws -> [ImportedSegment] {
        let (all, wait, failing) = lock.withLock { () -> ([ImportedSegment], Duration?, Bool) in
            reads.append((phrase, interval))
            return (rows, delay, fails)
        }
        if let wait { try await Task.sleep(for: wait) }
        if failing { throw CocoaError(.fileReadUnknown) }
        let found = all.filter { segment in
            (entryIDs?.contains(segment.entryID) ?? true) && AskCitations.contains(segment.text, quote: phrase)
                && (interval.map { $0.start <= segment.date && segment.date < $0.end } ?? true)
        }
        return Array(found.prefix(limit))
    }

    func entry(_ id: String) async throws -> [ImportedSegment]? {
        let (all, failing) = lock.withLock { () -> ([ImportedSegment], Bool) in
            entryReads += 1
            return (rows, fails)
        }
        if failing { throw CocoaError(.fileReadUnknown) }
        let found = all.filter { $0.entryID == id }.sorted { $0.ordinal < $1.ordinal }
        return found.isEmpty ? nil : found
    }
}

/// Private marks with recordings and day stretches the test can change. `stretches` nil is marks that can't say.
final class DayStretchMarks: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []
    private var stretches: [DateInterval]? = []

    func setRecordings(_ ids: Set<String>) { lock.withLock { self.ids = ids } }
    func setStretches(_ stretches: [DateInterval]?) { lock.withLock { self.stretches = stretches } }

    func privateRecordings(among ids: Set<String>) async -> Set<String> { lock.withLock { ids.intersection(self.ids) } }
    func privateRecordings(among ids: Set<String>, snapshots: [String: TranscriptSource]) async -> Set<String> {
        let marked = lock.withLock { ids.intersection(self.ids) }
        return marked.union(ids.filter { snapshots[$0]?.untrusted == true })
    }
    func privateDayStretches() async -> [DateInterval]? { lock.withLock { stretches } }
}

/// Marks that call nothing Private, not even an ID Keeper could never mark.
private struct NothingPrivate: PrivacyMarks {
    func privateRecordings(among ids: Set<String>) async -> Set<String> { [] }
    func privateDayStretches() async -> [DateInterval]? { [] }
}

private struct HistoryWorld {
    let index = AskIndex()
    let marks = DayStretchMarks()
    let store = MemoryAskStore()
    let probes = AskProbes()
    let ids = AskCounter()
    let history = MemoryImportedHistory()
    let today = "2026-11-30"

    /// Ask over the recordings (or none) and the imported history (or none), with `marks` or the world's.
    func engine(apple: [ScriptStep], unavailable: String? = nil, recordings: Bool = true, imported: Bool = true,
                marks: (any PrivacyMarks)? = nil) throws -> AskEngine {
        let now = askNoon(today)
        let ids = ids
        let index: any PassageIndexReading = recordings ? self.index : EmptyPassageIndex(zone: askZone)
        return AskEngine(retriever: PassageRetriever(index: index, marks: marks ?? self.marks, now: { now }),
                         model: OnDeviceAskModel(router: try askRouter(apple: apple, unavailable: unavailable, probes: probes)),
                         history: store, importedHistory: imported ? history : nil, now: { now }, makeID: { ids.id() })
    }
}

// MARK: Imported-only, mixed and ordinary answers

@Suite struct AskImportedHistoryAnswerTests {
    /// No recordings at all: the history alone answers, on device, labelled, and the citation opens its exact segment.
    @Test func importedHistoryAloneAnswersOnDeviceLabelledAndCitesItsSegment() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["Weekly sync", "SYNTHETIC-HIST the lantern budget is ninety coins"])
        let engine = try world.engine(apple: [.text(#"Ninety [1 "lantern budget is ninety"]."#), .finish], recordings: false)

        let answer = try #require(await collect(engine.ask("What was the lantern budget?")).turn?.answer)
        #expect(answer.kind == .model)
        #expect(answer.text == "Ninety [1].")
        #expect(answer.isGrounded)
        let citation = try #require(answer.citations.first)
        #expect(citation.isImported)
        #expect(citation.recordingID == entryA)
        #expect(citation.ordinal == 1)
        #expect(citation.passageHash == hashOf(entryA, 1, "SYNTHETIC-HIST the lantern budget is ninety coins"))
        #expect(citation.startOffset == 0 && citation.endOffset == 0)
        #expect(citation.sourceVersion == ImportedHistorySource.namespace)
        let link = try #require(citation.historyLink)
        #expect(link.entryID == entryA && link.segment == 1 && link.segmentHash == citation.passageHash)
        #expect(citation.sourceLink == .history(link))
        #expect(citation.sourceLink?.sourceLabel == ImportedHistorySource.label)
        #expect(AskRoute.opening(try #require(citation.sourceLink)) == .history(link))
        #expect(answer.notices.contains(.quotesHistory))
        #expect(answer.sources == [entryA])
        let reading = try #require(answer.provenance[entryA]?.first)
        #expect(reading.segment == 1)
        #expect(reading.segmentHash == citation.passageHash)
        #expect(reading.revision == nil && reading.version == nil)

        let request = try #require(world.probes.apple.requests.first)
        #expect(request.sources == .recordings([entryA]))
        #expect(ImportedHistorySource.mustStayOnDevice(request.sources))
        let sent = sentText(request)
        #expect(sent.contains(AskPromptText.passagesIntroWithHistory))
        #expect(sent.contains("[1] Limitless history, "))
        #expect(sent.contains("SYNTHETIC-HIST the lantern budget is ninety coins"))
        #expect(world.probes.offPhoneRequests == 0)
        #expect(world.probes.apple.requests.count == 1)
    }

    /// Recordings and history share the on-device budget, taking turns, and each citation names its own source.
    @Test func mixedSourcesAreNumberedTogetherAndEachCitationRoutesToItsSource() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["We raised the lantern budget to one hundred coins."])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget was ninety coins"])
        let reply = #"Ninety [2 "lantern budget was ninety"], then one hundred [1 "raised the lantern budget"]."#
        let engine = try world.engine(apple: [.text(reply), .finish])

        let answer = try #require(await collect(engine.ask("What happened with the lantern budget?")).turn?.answer)
        #expect(answer.citations.map(\.isImported) == [true, false])
        #expect(answer.citations.map(\.recordingID) == [entryA, askID(10)])
        #expect(answer.citations[0].sourceLink == AskHistoryLink(entryID: entryA, segment: 0,
                                                                  segmentHash: answer.citations[0].passageHash).map(AskSourceLink.history))
        #expect(answer.citations[1].sourceLink == .recording(PassageLink(recordingID: askID(10), offset: 0)))
        #expect(answer.citations[1].sourceLink?.sourceLabel == nil)
        #expect(answer.sources == [entryA, askID(10)])
        #expect(answer.notices.contains(.quotesHistory))
        let request = try #require(world.probes.apple.requests.first)
        #expect(request.passageCount == 2)
        #expect(request.sources == .recordings([entryA, askID(10)]))
        let sent = sentText(request)
        #expect(sent.contains("[2] Limitless history, "))
        #expect(!sent.contains("[1] Limitless history"))
    }

    /// The two lists take turns, best of each first, within the on-device budget.
    @Test func mixedTakesTurnsWithinTheBudget() throws {
        let passages = (0..<5).map { number in
            RetrievedPassage(IndexedPassage(recordingID: askID(UInt32(10 + number)), ordinal: 0, startOffset: 0, endOffset: 1,
                                            day: "2026-11-29", date: askNoon("2026-11-29"), text: "r\(number)", hash: "p\(number)",
                                            sourceRevision: nil, version: "v1"), isMatch: true)
        }
        let segments = (0..<5).map { ImportedSegment(entryID: entryA, ordinal: $0, segmentHash: "h\($0)", text: "h\($0)",
                                                     entryStart: askNoon("2026-11-20"), entryEnd: askNoon("2026-11-20")) }
        let mixed = AskEngine.mixed(passages, segments, limit: 6)
        #expect(mixed.map(\.text) == ["r0", "h0", "r1", "h1", "r2", "h2"])
        #expect(AskEngine.mixed([], segments, limit: 6).map(\.text) == ["h0", "h1", "h2", "h3", "h4"])
        #expect(AskEngine.mixed(Array(passages.prefix(1)), segments, limit: 4).map(\.text) == ["r0", "h0", "h1", "h2"])
    }

    /// Without a history (none imported, or no reader), Ask answers from recordings exactly as before: no label, no
    /// history notice, recordings-only sources.
    @Test func ordinaryRecordingAnswersAreUnchangedWithoutHistory() async throws {
        for imported in [true, false] {
            let world = HistoryWorld()
            world.history.set(.none)
            world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
            let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish], imported: imported)
            let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
            #expect(answer.notices.isEmpty, "\(imported)")
            #expect(answer.sources == [askID(10)])
            #expect(answer.citations.map(\.isImported) == [false])
            let request = try #require(world.probes.apple.requests.first)
            #expect(request.sources == .recordings([askID(10)]))
            #expect(sentText(request).contains(AskPromptText.passagesIntro))
            #expect(!sentText(request).contains("Limitless history"))
            #expect(world.history.phraseReads.isEmpty, "looking for no history reads none")
        }
        // A history with no match adds nothing either.
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST about the canoe"])
        world.index.add(askID(10), day: "2026-11-29", ["The kite is blue."])
        let engine = try world.engine(apple: [.text(#"Blue [1 "kite is blue"]."#), .finish])
        let answer = try #require(await collect(engine.ask("What colour is the kite?")).turn?.answer)
        #expect(answer.notices.isEmpty)
        #expect(answer.sources == [askID(10)])
        #expect(!sentText(world.probes.apple.requests.first).contains("SYNTHETIC-HIST"))
    }

    /// No model: the offered passages include history, labelled, routed to its entry, never played.
    @Test func noModelOffersLabelledHistoryResults() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["The lantern budget rose again."])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        let engine = try world.engine(apple: [.finish], unavailable: "Apple Intelligence is off.")
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        guard case .noModel = answer.kind else { Issue.record("expected no model: \(answer.kind)"); return }
        #expect(answer.results.count == 2)
        let firstImported = answer.results.first(where: \.isImported)
        let imported = try #require(firstImported)
        #expect(answer.notices.contains(.quotesHistory))
        #expect(imported.recordingID == entryA && imported.segment == 0 && imported.offset == 0)
        #expect(imported.segmentHash == hashOf(entryA, 0, "SYNTHETIC-HIST the lantern budget is ninety"))
        let hash = try #require(imported.segmentHash)
        let link = try #require(AskHistoryLink(entryID: entryA, segment: 0, segmentHash: hash))
        #expect(imported.sourceLink == .history(link))
        #expect(answer.results.first(where: { !$0.isImported })?.sourceLink == .recording(PassageLink(recordingID: askID(10), offset: 0)))
        #expect(world.probes.apple.requests.isEmpty && world.probes.offPhoneRequests == 0)
    }
}

// MARK: Scopes and ranking

@Suite struct AskImportedHistoryScopeTests {
    @Test(arguments: [false, true])
    func unrelatedMentionsCannotCrowdOutADatedMatch(acrossMidnight: Bool) async {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-30T00:00:00Z"),
                          Array(repeating: "Ada", count: ImportedHistoryRetriever.mentionLimit))
        if acrossMidnight {
            world.history.add(entryB, start: at("2026-11-29T23:59:00Z"), ["lantern", "Ada"])
        } else {
            world.history.add(entryB, start: askNoon("2026-11-29"), ["Ada", "lantern"])
        }
        let retriever = ImportedHistoryRetriever(reader: world.history, marks: world.marks)
        let result = await retriever.retrieve(question: "lantern", previous: [], days: "2026-11-29"..."2026-11-29",
                                              zone: utc, person: "Ada", limit: 6)
        #expect(result.segments.map(\.text) == ["lantern"])
        #expect(!result.capped)
    }

    @Test(arguments: [false, true])
    func noMentionReadWhenThereIsNothingToQualify(speakerHit: Bool) async {
        let world = HistoryWorld()
        world.history.add(entryA, start: askNoon("2026-11-20"),
                          Array(repeating: "Ada", count: ImportedHistoryRetriever.mentionLimit))
        if speakerHit {
            world.history.add(entryB, start: askNoon("2026-11-29"), ["lantern"], speaker: "Ada")
        }
        let retriever = ImportedHistoryRetriever(reader: world.history, marks: world.marks)
        let result = await retriever.retrieve(question: "lantern", previous: [], days: "2026-11-29"..."2026-11-29",
                                              zone: utc, person: "Ada", limit: 6)
        #expect(result.segments.count == (speakerHit ? 1 : 0))
        #expect(!result.capped)
        #expect(world.history.phraseReads.map(\.phrase) == ["lantern"])
    }

    @Test(arguments: [false, true])
    func privateOrBackwardsMentionsCannotQualifyAPublicHit(backwards: Bool) async {
        let world = HistoryWorld()
        let first = at("2026-11-29T00:00:00Z")
        let last = first.addingTimeInterval(600)
        let name = backwards ? first.addingTimeInterval(30) : first.addingTimeInterval(-60)
        world.history.addRaw(ImportedSegment(entryID: entryA, ordinal: 0, segmentHash: "name", text: "Ada",
                                             entryStart: first, entryEnd: last, start: name, end: name.addingTimeInterval(backwards ? -1 : 50)))
        world.history.addRaw(ImportedSegment(entryID: entryA, ordinal: 1, segmentHash: "hit", text: "lantern",
                                             entryStart: first, entryEnd: last, start: first.addingTimeInterval(60)))
        world.history.add(entryB, start: askNoon("2026-11-29"), ["Ada", "lantern allowed"])
        world.marks.setStretches([dayStretch("2026-11-28")])
        let retriever = ImportedHistoryRetriever(reader: world.history, marks: world.marks)
        let result = await retriever.retrieve(question: "lantern", previous: [], days: "2026-11-29"..."2026-11-29",
                                              zone: utc, person: "Ada", limit: 6)
        #expect(result.segments.map(\.text) == ["lantern allowed"])
        #expect(result.privateLeftOut)
    }

    @Test(arguments: [false, true])
    func aPersonMentionCanQualifyAHitAcrossMidnight(followUp: Bool) async {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-28T23:59:00Z"), ["Ada lantern outside", "lantern early"])
        world.history.add(entryB, start: at("2026-11-29T23:59:00Z"), ["lantern late", "Ada lantern outside"])
        let retriever = ImportedHistoryRetriever(reader: world.history, marks: world.marks)
        let days = "2026-11-29"..."2026-11-29"
        let result = await retriever.retrieve(question: followUp ? "what about" : "lantern",
                                              previous: followUp ? ["lantern"] : [], days: days, zone: utc, person: "Ada", limit: 6)
        #expect(result.status == .searched(revision: 1))
        #expect(result.segments.map(\.text) == ["lantern early", "lantern late"])

        world.marks.setStretches([dayStretch("2026-11-28")])
        let restricted = await retriever.retrieve(question: "lantern", previous: [], days: days, zone: utc, person: "Ada", limit: 6)
        #expect(restricted.segments.map(\.text) == ["lantern late"])
        #expect(restricted.privateLeftOut)
    }

    @Test(arguments: [false, true])
    func aBadMentionDoesNotOverrideASpeakerOrAnotherValidMention(validName: Bool) async {
        let world = HistoryWorld()
        let first = askNoon("2026-11-29")
        for id in [entryA, entryB] {
            world.history.addRaw(ImportedSegment(entryID: id, ordinal: 2, segmentHash: "", text: "Ada",
                                                 entryStart: first, entryEnd: first.addingTimeInterval(120)))
        }
        world.history.add(entryA, start: first, ["lantern spoken"], speaker: "Ada")
        world.history.add(entryB, start: first, ["lantern nearby", validName ? "Ada" : "other"])
        let retriever = ImportedHistoryRetriever(reader: world.history, marks: world.marks)
        let result = await retriever.retrieve(question: "lantern", previous: [], days: nil, zone: utc, person: "Ada", limit: 6)
        let expected = validName ? ["lantern spoken", "lantern nearby"] : ["lantern spoken"]
        #expect(result.segments.map(\.text) == expected)
        #expect(result.privateLeftOut == !validName)
    }

    @Test func aPersonOnlySearchKeepsMentionsWithinTheDay() async {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-28T23:59:00Z"), ["Ada before", "Ada today"])
        world.history.add(entryB, start: at("2026-11-30T00:00:00Z"), ["Ada after"])
        let retriever = ImportedHistoryRetriever(reader: world.history, marks: world.marks)
        let result = await retriever.retrieve(question: "what about", previous: [], days: "2026-11-29"..."2026-11-29",
                                              zone: utc, person: "Ada", limit: 6)
        #expect(result.segments.map(\.text) == ["Ada today"])
        #expect(world.history.phraseReads.count == 1)
        #expect(world.history.phraseReads.first?.interval == dayStretch("2026-11-29"))
    }

    /// A date scope reads only history starting in its days, in the passage index's zone.
    @Test func aDateScopeKeepsOlderHistoryOut() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-29T09:00:00Z"), ["SYNTHETIC-RECENT the lantern budget is ninety"])
        world.history.add(entryB, start: at("2026-10-01T09:00:00Z"), ["SYNTHETIC-OLD the lantern budget long ago"])
        let engine = try world.engine(apple: [.text(#"Ninety [1 "lantern budget is ninety"]."#), .finish], recordings: false)
        let answer = try #require(await collect(engine.ask("What about the lantern budget?", scope: AskScope(dates: .last7Days))).turn?.answer)
        #expect(answer.sources == [entryA])
        let sent = sentText(world.probes.apple.requests.first)
        #expect(sent.contains("SYNTHETIC-RECENT"))
        #expect(!sent.contains("SYNTHETIC-OLD"))
        let interval = try #require(world.history.phraseReads.first?.interval)
        #expect(interval.start == at("2026-11-24T00:00:00Z"))
        #expect(interval.end == at("2026-12-01T00:00:00Z"))
        #expect(world.history.phraseReads.allSatisfy { $0.interval == interval })

        // All days reads with no interval.
        let all = HistoryWorld()
        all.history.add(entryB, start: at("2026-10-01T09:00:00Z"), ["SYNTHETIC-OLD the lantern budget long ago"])
        let unscoped = try all.engine(apple: [.text(#"Long ago [1 "budget long ago"]."#), .finish], recordings: false)
        _ = await collect(unscoped.ask("What about the lantern budget?"))
        #expect(all.history.phraseReads.allSatisfy { $0.interval == nil })
        #expect(sentText(all.probes.apple.requests.first).contains("SYNTHETIC-OLD"))
    }

    /// A person scope keeps segments that person spoke or that sit near a mention of them in the same entry.
    @Test func aPersonScopeKeepsTheirWordsAndWordsNearTheirName() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-ADA the lantern is red"], speaker: "Ada")
        world.history.add(entryB, start: at("2026-11-21T09:00:00Z"),
                          ["Talked with Ada today", "SYNTHETIC-NEAR the lantern is green", "x", "x", "x", "x",
                           "SYNTHETIC-FAR the lantern is grey"])
        let engine = try world.engine(apple: [.text("Red and green."), .finish], recordings: false)
        _ = await collect(engine.ask("What colour was the lantern?", scope: AskScope(person: "Ada")))
        let sent = sentText(world.probes.apple.requests.first)
        #expect(sent.contains("SYNTHETIC-ADA"))
        #expect(sent.contains("SYNTHETIC-NEAR"))
        #expect(!sent.contains("SYNTHETIC-FAR"))
    }

    /// Hits holding the question's words together rank first, then more of its words, then earlier questions' words.
    @Test func hitsRankByTheQuestionsWordsThenTheStoresOrder() async throws {
        let history = MemoryImportedHistory()
        history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["budget only", "lantern only", "the lantern budget together",
                                                                  "budget and lantern apart"])
        let retriever = ImportedHistoryRetriever(reader: history, marks: NothingPrivate())
        let result = await retriever.retrieve(question: "lantern budget", previous: [], days: nil, zone: utc, person: nil, limit: 6)
        #expect(result.status == .searched(revision: 1))
        // "lantern" was read before "budget", so its hit keeps the earlier place among equals.
        #expect(result.segments.map(\.text) == ["the lantern budget together", "budget and lantern apart", "lantern only",
                                                "budget only"])
        #expect(history.phraseReads.map(\.phrase) == ["lantern budget", "lantern", "budget"])
        #expect(history.phraseReads.count <= 1 + AskEngine.phraseWords)
    }
}

// MARK: Privacy: Private days, unknown days, malformed sources

@Suite struct AskImportedHistoryPrivacyTests {
    /// History from a day marked Private is left out of Ask, and Ask says so; nothing reaches a model.
    @Test func historyFromAPrivateDayIsLeftOutAndSaid() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-29T09:00:00Z"), ["SYNTHETIC-PRIVATE the orchard plan is ready"])
        world.marks.setStretches([dayStretch("2026-11-29")])
        let engine = try world.engine(apple: [.text("should never run"), .finish], recordings: false)
        let (events, turn) = await collect(engine.ask("What about the orchard plan?"))
        let answer = try #require(turn?.answer)
        #expect(answer.kind != .model)
        #expect(answer.notices.contains(.historyPrivateLeftOut))
        #expect(answer.citations.isEmpty && answer.results.isEmpty && answer.sources.isEmpty)
        #expect(world.probes.apple.requests.isEmpty && world.probes.offPhoneRequests == 0)
        #expect(!String(describing: events).contains("SYNTHETIC-PRIVATE"))
        #expect(!String(describing: events).contains(entryA))
    }

    /// Private days are judged by instants: an entry crossing midnight into a Private day, an entry inside a day marked
    /// in another zone, and an entry ending at a Private day's first instant are all left out; one starting at its end
    /// is not.
    @Test func privateDaysAreJudgedByInstantsAcrossMidnightAndZones() async {
        func segment(_ start: String, _ end: String) -> ImportedSegment {
            ImportedSegment(entryID: entryA, ordinal: 0, segmentHash: "h", text: "t", entryStart: at(start), entryEnd: at(end))
        }
        let marks = DayStretchMarks()
        marks.setStretches([dayStretch("2026-11-29")])
        let crossing = segment("2026-11-28T23:30:00Z", "2026-11-29T00:30:00Z")
        let touching = segment("2026-11-28T23:00:00Z", "2026-11-29T00:00:00Z")
        let after = segment("2026-11-30T00:00:00Z", "2026-11-30T01:00:00Z")
        let before = segment("2026-11-28T10:00:00Z", "2026-11-28T11:00:00Z")
        let judged = await ImportedHistoryPrivacy.judge([crossing, touching, after, before], marks: marks)
        #expect(judged.allowed == [after, before])
        #expect(judged.privateLeftOut && !judged.daysUnknown)

        // 2026-11-29 marked as listed in Tokyo runs 15:00 on the 28th to 15:00 on the 29th, UTC.
        marks.setStretches([dayStretch("2026-11-29", in: tokyo)])
        let tokyoEvening = segment("2026-11-28T20:00:00Z", "2026-11-28T21:00:00Z")
        let utcEvening = segment("2026-11-29T16:00:00Z", "2026-11-29T17:00:00Z")
        let zoned = await ImportedHistoryPrivacy.judge([tokyoEvening, utcEvening], marks: marks)
        #expect(zoned.allowed == [utcEvening])

        // A segment whose own times stray into the Private day is left out even when its entry's times don't.
        marks.setStretches([dayStretch("2026-11-29")])
        var stray = before
        stray.end = at("2026-11-29T00:00:01Z")
        #expect(await ImportedHistoryPrivacy.judge([stray], marks: marks).allowed.isEmpty)
    }

    /// Marks that can't list their days (unreadable, or written before 6a-4) keep every segment out, and Ask says why;
    /// recordings still answer.
    @Test func unknownPrivateDaysFailClosed() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["The lantern budget rose to one hundred."])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        world.marks.setStretches(nil)
        for marks in [world.marks as any PrivacyMarks, SwitchableMarks()] {
            let engine = try world.engine(apple: [.text(#"One hundred [1 "rose to one hundred"]."#), .finish], marks: marks)
            let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
            #expect(answer.kind == .model)
            #expect(answer.notices.contains(.historyNotSearched(AskWording.historyDaysUnknown)))
            #expect(!answer.notices.contains(.quotesHistory))
            #expect(answer.sources == [askID(10)])
            #expect(!sentText(world.probes.apple.requests.last).contains("SYNTHETIC-HIST"))
        }
        let judged = await ImportedHistoryPrivacy.judge([ImportedSegment(entryID: entryA, ordinal: 0, segmentHash: "h", text: "t",
                                                                         entryStart: askNoon("2026-11-20"), entryEnd: askNoon("2026-11-20"))],
                                                        marks: SwitchableMarks())
        #expect(judged.allowed.isEmpty && judged.daysUnknown)
    }

    /// A segment is history only under a well-formed imported ID: a recording ID, a malformed namespace claim, or
    /// damaged times keep it out, and an opaque ID is never treated as a recording.
    @Test func malformedOrDamagedSegmentsAreNeverUsed() async throws {
        let start = askNoon("2026-11-20")
        let rows = [
            ImportedSegment(entryID: askID(10), ordinal: 0, segmentHash: "h", text: "SYNTHETIC-POSING the lantern budget", entryStart: start,
                            entryEnd: start),
            ImportedSegment(entryID: "limitless-history:legacy", ordinal: 0, segmentHash: "h", text: "SYNTHETIC-LEGACY the lantern budget",
                            entryStart: start, entryEnd: start),
            ImportedSegment(entryID: entryA.uppercased(), ordinal: 0, segmentHash: "h", text: "SYNTHETIC-UPPER the lantern budget",
                            entryStart: start, entryEnd: start),
            ImportedSegment(entryID: entryA, ordinal: 0, segmentHash: "h", text: "SYNTHETIC-BACKWARDS the lantern budget",
                            entryStart: start, entryEnd: start.addingTimeInterval(-60)),
            ImportedSegment(entryID: entryA, ordinal: 1, segmentHash: "h", text: "SYNTHETIC-ENDLESS the lantern budget",
                            entryStart: start, entryEnd: start.addingTimeInterval(ImportedSegment.longestSpan + 1)),
        ]
        let judged = await ImportedHistoryPrivacy.judge(rows, marks: NothingPrivate())
        #expect(judged.allowed.isEmpty)
        #expect(judged.privateLeftOut)

        let world = HistoryWorld()
        for row in rows { world.history.addRaw(row) }
        let engine = try world.engine(apple: [.text("should never run"), .finish], recordings: false)
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.kind != .model)
        #expect(answer.notices.contains(.historyPrivateLeftOut))
        #expect(world.probes.apple.requests.isEmpty)
    }

    /// Every recording match Private but history allowed: the answer uses the history and still says recordings were
    /// left out.
    @Test func historyAnswersWhileEveryRecordingMatchIsPrivate() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["SYNTHETIC-PRIV-REC the lantern budget is secret."])
        world.marks.setRecordings([askID(10)])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        let engine = try world.engine(apple: [.text(#"Ninety [1 "lantern budget is ninety"]."#), .finish])
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.kind == .model)
        #expect(answer.notices.contains(.privateLeftOut))
        #expect(answer.sources == [entryA])
        #expect(!sentText(world.probes.apple.requests.first).contains("SYNTHETIC-PRIV-REC"))
    }

    /// `StoredPrivacyMarks` lists its stored and held day marks' stretches, and nil when its file can't be read.
    @Test func storedMarksListTheirDayStretches() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "ask-history-marks-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let library = AssistantLibrary(support: support)
        let pending = PendingPrivateMarks()
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex(), pending: pending)
        let empty = await marks.privateDayStretches()
        #expect(empty == [])
        try library.setPrivate(true, day: "2026-11-29", shown: dayStretch("2026-11-29", in: tokyo), timeZone: "Asia/Tokyo")
        let stored = await marks.privateDayStretches()
        #expect(stored == [dayStretch("2026-11-29", in: tokyo)])
        pending.hold(PrivateMarkSet(dayMarks: [PrivateDayMark(day: "2026-11-27", timeZone: "UTC", shown: dayStretch("2026-11-27"))]),
                     key: "d:held")
        let held = Set(await marks.privateDayStretches() ?? [])
        #expect(held == [dayStretch("2026-11-29", in: tokyo), dayStretch("2026-11-27")])
        let file = support.appending(path: AssistantLibrary.folderName).appending(path: "private-marks.json")
        try Data("{ not marks".utf8).write(to: file)
        let unreadable = await marks.privateDayStretches()
        #expect(unreadable == nil)
    }
}

// MARK: Stale, changing and unavailable history

@Suite struct AskImportedHistoryFreshnessTests {
    /// While an import runs, Ask doesn't read the history and says why; recordings still answer.
    @Test func anImportInProgressSkipsTheHistory() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["The lantern budget rose to one hundred."])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        world.history.set(.importing)
        let engine = try world.engine(apple: [.text(#"One hundred [1 "rose to one hundred"]."#), .finish])
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.kind == .model)
        #expect(answer.notices.contains(.historyNotSearched(AskWording.historyImporting)))
        #expect(answer.sources == [askID(10)])
        #expect(world.history.phraseReads.isEmpty)

        world.history.set(.unavailable)
        let locked = try world.engine(apple: [.text(#"One hundred [1 "rose to one hundred"]."#), .finish])
        let second = try #require(await collect(locked.ask("What about the lantern budget?")).turn?.answer)
        #expect(second.notices.contains(.historyNotSearched(AskWording.historyUnavailable)))
        #expect(world.history.phraseReads.isEmpty)
    }

    /// Only history, but an import running: never "every match is Private".
    @Test func skippedHistoryNeverClaimsEveryMatchIsPrivate() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["The lantern budget is secret."])
        world.marks.setRecordings([askID(10)])
        world.history.set(.importing)
        let engine = try world.engine(apple: [.finish])
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.kind != .allMatchesPrivate)
        #expect(answer.notices.contains(.historyNotSearched(AskWording.historyImporting)))
    }

    /// An import that ends while Ask reads (the revision moves between its two availability reads) makes the reads stale.
    @Test func historyThatChangesWhileReadIsNotUsed() async throws {
        let history = MemoryImportedHistory()
        history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        history.changeOnAvailabilityCall(2)
        let retriever = ImportedHistoryRetriever(reader: history, marks: NothingPrivate())
        let result = await retriever.retrieve(question: "lantern budget", previous: [], days: nil, zone: utc, person: nil, limit: 6)
        #expect(result.status == .skipped(AskWording.historyChanged))
        #expect(result.segments.isEmpty)
        #expect(result.notices == [.historyNotSearched(AskWording.historyChanged)])
    }

    /// An import that ends after retrieval but before the request is assembled keeps the history out of the request.
    @Test func historyThatChangesBeforeAssemblyIsNotSent() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        world.history.changeOnAvailabilityCall(3)
        let engine = try world.engine(apple: [.text("should never run"), .finish], recordings: false)
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.kind == .nothingUsable)
        #expect(answer.notices.contains(.historyNotSearched(AskWording.historyChanged)))
        #expect(world.probes.apple.requests.isEmpty)

        // The same for passages offered with no model.
        let offline = HistoryWorld()
        offline.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        offline.history.changeOnAvailabilityCall(3)
        let noModel = try offline.engine(apple: [.finish], unavailable: "Apple Intelligence is off.", recordings: false)
        let offered = try #require(await collect(noModel.ask("What about the lantern budget?")).turn?.answer)
        #expect(offered.results.isEmpty)
        #expect(offered.notices.contains(.historyNotSearched(AskWording.historyChanged)))
    }

    /// A Private day marked after retrieval but before assembly keeps that history out of the request.
    @Test func aPrivateDayMarkedBeforeAssemblyKeepsTheHistoryOut() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-29T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        // Assembly judges again; marks change between the retriever's reads and assembly.
        let marks = MarksThatChange(after: 1, to: [dayStretch("2026-11-29")])
        let engine = try world.engine(apple: [.text("should never run"), .finish], recordings: false, marks: marks)
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        #expect(answer.kind == .nothingUsable)
        #expect(answer.notices.contains(.historyPrivateLeftOut))
        #expect(world.probes.apple.requests.isEmpty)
    }

    /// A read stuck behind an import past the deadline: Ask goes on without the history.
    @Test func aReadPastTheDeadlineIsDropped() async {
        let history = MemoryImportedHistory()
        history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        history.setDelay(.seconds(2))
        let retriever = ImportedHistoryRetriever(reader: history, marks: NothingPrivate(), deadline: .milliseconds(50))
        let result = await retriever.retrieve(question: "lantern budget", previous: [], days: nil, zone: utc, person: nil, limit: 6)
        #expect(result.status == .skipped(AskWording.historyUnavailable))
        #expect(result.segments.isEmpty)

        history.setDelay(nil)
        history.setFails(true)
        let failed = await retriever.retrieve(question: "lantern budget", previous: [], days: nil, zone: utc, person: nil, limit: 6)
        #expect(failed.status == .skipped(AskWording.historyUnavailable))
    }

    /// The deadline returns a quick read's value and passes on its error.
    @Test func theDeadlinePassesQuickResultsThrough() async throws {
        let value = try await ImportedHistoryDeadline.run(.seconds(5)) { 42 }
        #expect(value == 42)
        await #expect(throws: CocoaError.self) {
            _ = try await ImportedHistoryDeadline.run(.seconds(5)) { () async throws -> Int in throw CocoaError(.fileReadUnknown) }
        }
        await #expect(throws: ImportedHistoryReadExpired.self) {
            _ = try await ImportedHistoryDeadline.run(.milliseconds(20)) { () async throws -> Int in
                try await Task.sleep(for: .seconds(2))
                return 1
            }
        }
    }
}

/// Day stretches that change after `after` reads: the retriever reads once, assembly reads again.
final class MarksThatChange: PrivacyMarks, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private let after: Int
    private let later: [DateInterval]

    init(after: Int, to later: [DateInterval]) {
        self.after = after
        self.later = later
    }

    func privateRecordings(among ids: Set<String>) async -> Set<String> { [] }
    func privateDayStretches() async -> [DateInterval]? {
        lock.withLock {
            reads += 1
            return reads > after ? later : []
        }
    }
}

// MARK: Provenance through follow-ups and saved chats

@Suite struct AskImportedHistoryProvenanceTests {
    /// History sent but not cited still counts as a source, so a follow-up judges the earlier answer by it: sent
    /// again while the segment is stored as read, left out once its day is Private.
    @Test func uncitedHistoryIsASourceAndAFollowUpRechecksIt() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["We raised the lantern budget to one hundred coins."])
        world.index.add(askID(20), day: "2026-11-29", ["The deposit is two months."], from: 1)
        world.history.add(entryA, start: at("2026-11-28T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget was ninety"])
        let first = try world.engine(apple: [.text(#"SECRET-FIRST one hundred [1 "raised the lantern budget"]."#), .finish])
        let opening = try #require(await collect(first.ask("What about the lantern budget?")).turn)
        let answer = try #require(opening.answer)
        #expect(answer.citations.allSatisfy { !$0.isImported })
        #expect(answer.sources.contains(entryA), "uncited history is still a source")
        #expect(answer.provenance[entryA]?.first?.segmentHash == hashOf(entryA, 0, "SYNTHETIC-HIST the lantern budget was ninety"))
        #expect(answer.notices.contains(.quotesHistory))

        // Unchanged: the follow-up carries the earlier answer, and its sources and readings with it.
        let allowed = try world.engine(apple: [.text(#"Two months [1 "deposit is two months"]."#), .finish])
        let followUp = try #require(await collect(allowed.ask("And the deposit?", chatID: opening.chatID)).turn?.answer)
        #expect(sentText(world.probes.apple.requests.last).contains("SECRET-FIRST"))
        #expect(followUp.sources.contains(entryA))
        #expect(followUp.notices.contains(.quotesHistory), "an earlier answer drawn from history counts")
        #expect(followUp.provenance[entryA]?.contains { $0.segment == 0 } == true)

        // The entry's day is now Private: the earlier answer is left out, its question kept.
        world.marks.setStretches([dayStretch("2026-11-28")])
        let later = try world.engine(apple: [.text(#"Two months [1 "deposit is two months"]."#), .finish])
        let after = try #require(await collect(later.ask("And the deposit again?", chatID: opening.chatID)).turn?.answer)
        let request = try #require(world.probes.apple.requests.last)
        #expect(!sentText(request).contains("SECRET-FIRST"))
        #expect(!sentText(request).contains("SYNTHETIC-HIST"))
        #expect(sentText(request).contains(AskPromptText.answerLeftOut))
        #expect(sentText(request).contains("What about the lantern budget?"))
        #expect(!after.sources.contains(entryA))
        #expect(!ImportedHistorySource.mustStayOnDevice(request.sources))
    }

    /// An earlier answer drawn from history is sent again only while every segment it was given is stored with the
    /// same hash, the history is readable, and Ask has a history reader at all.
    @Test func anEarlierAnswerIsLeftOutOnceItsHistoryChangesOrGoes() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget was ninety"])
        let first = try world.engine(apple: [.text(#"SECRET-FIRST ninety [1 "lantern budget was ninety"]."#), .finish], recordings: false)
        let answer = try #require(await collect(first.ask("What about the lantern budget?")).turn?.answer)
        let engine = try world.engine(apple: [.finish], recordings: false)
        #expect(await engine.answerMaySend(answer))

        // No reader (history deleted, or a build without it): never sent.
        let without = try world.engine(apple: [.finish], recordings: false, imported: false)
        #expect(!(await without.answerMaySend(answer)))
        // An import running, or the copy unreadable.
        world.history.set(.importing)
        #expect(!(await engine.answerMaySend(answer)))
        world.history.set(.unavailable)
        #expect(!(await engine.answerMaySend(answer)))
        world.history.set(.ready(revision: 5))
        #expect(await engine.answerMaySend(answer))
        // Private days unknown.
        world.marks.setStretches(nil)
        #expect(!(await engine.answerMaySend(answer)))
        world.marks.setStretches([])
        // The segment's words changed in a re-import.
        world.history.replace(entryA, ordinal: 0, text: "SYNTHETIC-HIST the lantern budget was eighty")
        #expect(!(await engine.answerMaySend(answer)))
        world.history.replace(entryA, ordinal: 0, text: "SYNTHETIC-HIST the lantern budget was ninety")
        #expect(await engine.answerMaySend(answer))
        // A read that fails.
        world.history.setFails(true)
        #expect(!(await engine.answerMaySend(answer)))
        world.history.setFails(false)
        // The entry is gone.
        world.history.remove(entryA)
        #expect(!(await engine.answerMaySend(answer)))
    }

    /// Readings that don't name a segment, a hash and a span, or that name a malformed ID, never vouch for an answer.
    @Test func incompleteReadingsNeverVouch() async throws {
        let history = MemoryImportedHistory()
        history.add(entryA, start: askNoon("2026-11-20"), ["SYNTHETIC-HIST words"])
        let retriever = ImportedHistoryRetriever(reader: history, marks: NothingPrivate())
        let span = DateInterval(start: askNoon("2026-11-20"), duration: 60)
        let good = AskSourceProvenance(importedSegment: 0, hash: hashOf(entryA, 0, "SYNTHETIC-HIST words"), entrySpan: span)
        #expect(await retriever.readingsAllowed([entryA], provenance: [entryA: [good]]))
        var noHash = good
        noHash.segmentHash = nil
        var noSegment = good
        noSegment.segment = nil
        var noSpan = good
        noSpan.span = nil
        var wrongSegment = good
        wrongSegment.segment = 3
        for reading in [noHash, noSegment, noSpan, wrongSegment, AskSourceProvenance(revision: "r", version: "v", span: span)] {
            #expect(!(await retriever.readingsAllowed([entryA], provenance: [entryA: [reading]])), "\(reading)")
            #expect(!(await retriever.readingsAllowed([entryA], provenance: [entryA: [good, reading]])), "\(reading)")
        }
        #expect(!(await retriever.readingsAllowed([entryA], provenance: [:])))
        #expect(!(await retriever.readingsAllowed([entryA.uppercased()], provenance: [entryA.uppercased(): [good]])))
        // A span read then that touches a Private day keeps the answer out, even if the entry as stored now doesn't.
        let marks = DayStretchMarks()
        marks.setStretches([DateInterval(start: span.end.addingTimeInterval(30), duration: 10)])
        let stored = ImportedHistoryRetriever(reader: history, marks: marks)
        #expect(await stored.readingsAllowed([entryA], provenance: [entryA: [good]]), "the entry as stored doesn't touch it")
        var widened = good
        widened.span = DateInterval(start: span.start, duration: 120)
        let strict = ImportedHistoryRetriever(reader: history, marks: marks)
        #expect(!(await strict.readingsAllowed([entryA], provenance: [entryA: [widened]])))
    }

    /// A saved answer that quotes history decodes as it was saved, its citation still opens the exact segment, and a
    /// follow-up still judges it by its readings. Answers saved before 6a-4 decode as before.
    @Test func savedChatsQuotingHistoryDecodeAndAreJudgedOnReopen() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["We raised the lantern budget to one hundred coins."])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget was ninety"])
        let engine = try world.engine(apple: [.text(#"Ninety [2 "lantern budget was ninety"] then [1 "raised the lantern budget"]."#), .finish])
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)

        let data = try JSONEncoder().encode(answer)
        let decoded = try JSONDecoder().decode(AskAnswer.self, from: data)
        #expect(decoded == answer)
        #expect(decoded.citations.first?.historyLink == answer.citations.first?.historyLink)
        #expect(decoded.citations.first?.historyLink != nil)
        #expect(decoded.provenance[entryA] == answer.provenance[entryA])
        let reopened = try world.engine(apple: [.finish])
        #expect(await reopened.answerMaySend(decoded))
        world.marks.setStretches([dayStretch("2026-11-20")])
        #expect(!(await reopened.answerMaySend(decoded)))

        // Rows saved before 6a-4.
        let oldReading = try JSONDecoder().decode(AskSourceProvenance.self,
                                                  from: Data(#"{"revision":"10:10:1","version":"v1","untrusted":false}"#.utf8))
        #expect(oldReading.segment == nil && oldReading.segmentHash == nil && oldReading.revision == "10:10:1")
        let oldResult = try JSONDecoder().decode(AskSearchResult.self,
                                                 from: Data(#"{"recordingID":"dev:1:e1:10:0","offset":3,"text":"kite"}"#.utf8))
        #expect(oldResult.segment == nil && oldResult.sourceLink == .recording(PassageLink(recordingID: askID(10), offset: 3)))
        let notices: [AskNotice] = [.privateLeftOut, .quotesHistory, .historyPrivateLeftOut, .historyNotSearched("x")]
        #expect(try JSONDecoder().decode([AskNotice].self, from: JSONEncoder().encode(notices)) == notices)
    }
}

// MARK: Citation routing and stars

@Suite struct AskImportedHistoryRoutingTests {
    @Test func citationsRouteByTheirSourceAndMalformedClaimsOpenNothing() {
        func citation(_ id: String, ordinal: Int = 2, hash: String = "hash") -> AskCitation {
            AskCitation(number: 1, recordingID: id, ordinal: ordinal, startOffset: 0, endOffset: 0, date: askNoon("2026-11-20"),
                        quote: "q", passageHash: hash, recordingRevision: nil, sourceVersion: ImportedHistorySource.namespace)
        }
        let good = citation(entryA)
        #expect(good.sourceLink == .history(AskHistoryLink(entryID: entryA, segment: 2, segmentHash: "hash")!))
        for bad in [citation(entryA.uppercased()), citation("limitless-history:legacy"), citation(" " + entryA),
                    citation(entryA, ordinal: -1), citation(entryA, hash: "")] {
            #expect(bad.isImported)
            #expect(bad.historyLink == nil)
            #expect(bad.sourceLink == nil, "\(bad.recordingID)")
        }
        #expect(AskHistoryLink(entryID: askID(10), segment: 0, segmentHash: "h") == nil, "a recording is never opened as history")
        let recording = AskCitation(number: 1, recordingID: askID(10), ordinal: 0, startOffset: 12, endOffset: 20, date: askNoon("2026-11-20"),
                                    quote: "q", passageHash: "p", recordingRevision: "r", sourceVersion: "v1")
        #expect(!recording.isImported)
        #expect(recording.sourceLink == .recording(PassageLink(recordingID: askID(10), offset: 12)))
        #expect(AskRoute.opening(.recording(recording.link)) == .passage(recordingID: askID(10), offset: 12))

        var result = AskSearchResult(imported: ImportedSegment(entryID: entryA, ordinal: 4, segmentHash: "h4", text: "t",
                                                                entryStart: askNoon("2026-11-20"), entryEnd: askNoon("2026-11-20")))
        #expect(result.sourceLink == .history(AskHistoryLink(entryID: entryA, segment: 4, segmentHash: "h4")!))
        result.segmentHash = nil
        #expect(result.sourceLink == nil)
    }

    /// Stars mark recording passages only: a history citation is refused, and nothing is written.
    @Test func historyCitationsCannotBeStarred() async throws {
        let world = HistoryWorld()
        let stars = AskStars(history: world.store, index: world.index, marks: world.marks)
        let citation = AskCitation(number: 1, recordingID: entryA, ordinal: 0, startOffset: 0, endOffset: 0, date: askNoon("2026-11-20"),
                                   quote: "q", passageHash: "h", recordingRevision: nil, sourceVersion: ImportedHistorySource.namespace)
        await #expect(throws: AskStarRefused.self) { try await stars.star(citation) }
        await #expect(throws: AskStarRefused.self) { _ = try await stars.toggle(citation) }
        let starred = await world.store.stars()
        #expect(starred.isEmpty)
    }
}

// MARK: Never off this iPhone

@Suite struct AskImportedHistoryOffPhoneTests {
    /// A model source that reports a destination off the phone is never sent a request carrying history.
    @Test func aDestinationOffThePhoneIsNeverSentHistory() async throws {
        final class Recorder: AskModelSource, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            var streams: Int { lock.withLock { count } }
            func status() async -> AskModelStatus {
                .ready(AskDestination(locality: .cloud, model: ModelRef(provider: "cloud", model: "big"), modelName: "Cloud"))
            }
            func stream(_ request: ModelRequest) -> AsyncThrowingStream<RoutedEvent, Error> {
                lock.withLock { count += 1 }
                return AsyncThrowingStream { $0.finish() }
            }
        }
        let world = HistoryWorld()
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget is ninety"])
        let recorder = Recorder()
        let now = askNoon(world.today)
        let engine = AskEngine(retriever: PassageRetriever(index: EmptyPassageIndex(zone: askZone), marks: world.marks, now: { now }),
                               model: recorder, history: world.store, importedHistory: world.history, now: { now })
        let (events, turn) = await collect(engine.ask("What about the lantern budget?"))
        let answer = try #require(turn?.answer)
        #expect(answer.state == .failed(AskWording.failed(AskModelLeftPhone())))
        #expect(recorder.streams == 0)
        #expect(!events.contains { if case .answering = $0 { true } else { false } })
    }

    /// The request Ask sent on device, and an answer's sources, are refused by the outbound gate with every switch on
    /// and nothing Private, by the off-phone source check, and by a hand-off with export turned on, mixed or alone.
    @Test func everyOutboundCheckRefusesWhatAskReadFromHistory() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["We raised the lantern budget to one hundred coins."])
        world.history.add(entryA, start: at("2026-11-20T09:00:00Z"), ["SYNTHETIC-HIST the lantern budget was ninety"])
        let engine = try world.engine(apple: [.text(#"Ninety [2 "lantern budget was ninety"] then [1 "raised the lantern budget"]."#), .finish])
        let answer = try #require(await collect(engine.ask("What about the lantern budget?")).turn?.answer)
        let request = try #require(world.probes.apple.requests.first)
        #expect(world.probes.offPhoneRequests == 0)

        let policies: [Feature: FeaturePolicy] = [.ask: FeaturePolicy(allowHomeNetwork: true, allowCloud: true,
                                                                      allowOffDeviceInBackground: true)]
        let gate = OutboundGate(policies: { policies }, marks: NothingPrivate())
        let catalog = try ModelCatalog.resolve(defaults: Data(askConfig.utf8), user: nil)
        for providerID in ["cloud", "mac"] {
            let spec = try #require(catalog.provider(providerID))
            let url = try #require(spec.baseURL)
            for sources in [request.sources, .recordings(answer.sources), .recordings([entryA])] {
                for background in [false, true] {
                    let refusal = await gate.check(provider: spec, url: url, purpose: .feature(.ask, background: background, sources: sources))
                    #expect(refusal == .privateMaterial, "\(providerID) \(sources)")
                }
            }
            // The control: the recording alone may go with every switch open.
            let control = await gate.check(provider: spec, url: url, purpose: .feature(.ask, background: false, sources: .recordings([askID(10)])))
            #expect(control == nil)
        }

        let items = [SourcedItem(sources: answer.sources, value: "answer"), SourcedItem(sources: [entryA], value: "history")]
        let offPhone = await SourceCheck.filter(items, marks: NothingPrivate(), destination: .offPhone)
        #expect(offPhone.allowed.isEmpty)

        let composer = HandoffComposer(marks: NothingPrivate(), timeZone: utc, exportEnabled: true)
        let passages = answer.citations.map {
            HandoffPassage(recordingID: $0.recordingID, recordingStart: $0.date, offset: $0.startOffset, endOffset: $0.endOffset,
                           date: $0.date, text: $0.isImported ? "SYNTHETIC-HIST the lantern budget was ninety" : "raised the lantern budget")
        }
        let payload = try await composer.compose(question: nil, passages: passages)
        #expect(!payload.text.contains("SYNTHETIC-HIST"))
        #expect(!payload.sourceRecordingIDs.contains(entryA))
        await #expect(throws: HandoffRefusal.self) {
            _ = try await composer.compose(question: nil, passages: passages.filter { ImportedHistorySource.claimsNamespace($0.recordingID) })
        }
        #expect(KeeperFeatures.transcriptExport == false)
        #expect(KeeperFeatures.cloudAsk == false)
    }
}

// MARK: Changes during a read

/// Forces changes at the store boundary, without depending on scheduler timing.
private struct ObservedImportedHistory: ImportedHistoryReading {
    let base: MemoryImportedHistory
    var onSearch: @Sendable () -> Void = {}
    var onEntry: @Sendable () -> Void = {}
    var onAvailability: @Sendable () -> Void = {}

    func availability() async -> ImportedHistoryAvailability {
        let value = await base.availability()
        onAvailability()
        return value
    }

    func segments(matching phrase: String, startingIn interval: DateInterval?, entryIDs: Set<String>?, limit: Int) async throws -> [ImportedSegment] {
        onSearch()
        return try await base.segments(matching: phrase, startingIn: interval, entryIDs: entryIDs, limit: limit)
    }

    func entry(_ id: String) async throws -> [ImportedSegment]? {
        onEntry()
        return try await base.entry(id)
    }
}

@Suite struct AskImportedHistoryRegressionTests {
    @Test(arguments: [false, true])
    func stopDuringHistorySearchWinsOverFallback(hasHit: Bool) async throws {
        let world = HistoryWorld()
        if hasHit { world.history.add(entryA, start: askNoon(world.today), ["SYNTHETIC lantern"]) }
        let control = AskControl()
        var engine = try world.engine(apple: [.finish], unavailable: "Off", recordings: false)
        engine.importedHistory = ObservedImportedHistory(base: world.history, onSearch: { control.stop() })
        let turn = AskTurn(id: "t", chatID: "c", position: 0, question: "lantern", scope: AskScope(), asked: askNoon(world.today))
        let answer = await engine.answer(for: turn, earlier: [], control: control, emit: { _ in })
        #expect(control.isStopped)
        #expect(answer.state == .stopped)
        #expect(answer.results.isEmpty)
        #expect(world.probes.apple.requests.isEmpty)
    }

    @Test func cancellingAHistoryReadCancelsItsWorker() async {
        let (started, start) = AsyncStream<Void>.makeStream()
        let (ended, end) = AsyncStream<Bool>.makeStream()
        let task = Task {
            try await ImportedHistoryDeadline.run(.seconds(5)) {
                start.yield(())
                defer { end.yield(Task.isCancelled) }
                try await Task.sleep(for: .seconds(1))
                return 42
            }
        }
        var starts = started.makeAsyncIterator()
        _ = await starts.next()
        task.cancel()
        let result = await task.result
        if case .failure(let error) = result {
            #expect(error is CancellationError)
        } else {
            Issue.record("A cancelled history read returned its value")
        }
        var ends = ended.makeAsyncIterator()
        let cancelled = await ends.next()
        #expect(cancelled == true)
    }

    @Test func malformedSegmentTimesAndCitationKeysAreLeftOut() async {
        let start = askNoon("2026-11-20")
        let end = start.addingTimeInterval(60)
        let good = ImportedSegment(entryID: entryA, ordinal: 0, segmentHash: "h", text: "SYNTHETIC",
                                   entryStart: start, entryEnd: end, start: start, end: end)
        var backwards = good
        backwards.start = end
        backwards.end = start
        var negative = good
        negative.ordinal = -1
        var blank = good
        blank.segmentHash = ""
        #expect(backwards.span == nil)
        let judged = await ImportedHistoryPrivacy.judge([backwards, negative, blank, good], marks: NothingPrivate())
        #expect(judged.allowed == [good])
        #expect(judged.privateLeftOut)
    }

    @Test func aCappedHistorySearchCannotClaimAllMatchesArePrivate() async throws {
        let world = HistoryWorld()
        world.index.add(askID(10), day: "2026-11-29", ["lantern"])
        world.marks.setRecordings([askID(10)])
        world.marks.setStretches([dayStretch("2026-11-20")])
        world.history.add(entryA, start: askNoon("2026-11-20"),
                          Array(repeating: "lantern", count: ImportedHistoryRetriever.scanLimit))
        world.history.add(entryB, start: askNoon("2026-11-21"), ["lantern"])
        let engine = try world.engine(apple: [.finish])
        let answer = try #require(await collect(engine.ask("lantern")).turn?.answer)
        #expect(answer.notices.contains(.historyPrivateLeftOut))
        #expect(answer.kind != .allMatchesPrivate)
        #expect(answer.notices.contains(.searchIncomplete))
    }

    @Test(arguments: [false, true])
    func historyTermBudgetLimitsAllPrivateClaims(extraTerm: Bool) async throws {
        let world = HistoryWorld()
        let day = "2026-11-20"
        world.index.add(askID(10), day: day, ["alpha"])
        world.marks.setRecordings([askID(10)])
        world.history.add(entryA, start: askNoon(day), ["lantern"])
        let engine = try world.engine(apple: [.finish])
        let scope = AskScope(dates: .custom(from: day, through: day))
        let question = "alpha bravo charlie delta echo foxtrot golf hotel" + (extraTerm ? " lantern" : "")
        #expect(QueryTerms.plan(question: question).all.count == AskEngine.phraseWords + (extraTerm ? 1 : 0))
        let answer = try #require(await collect(engine.ask(question, scope: scope)).turn?.answer)
        #expect(world.history.phraseReads.contains { $0.phrase == "alpha" })
        #expect(!world.history.phraseReads.contains { $0.phrase == "lantern" })
        #expect((answer.kind == .allMatchesPrivate) == !extraTerm)
        #expect(answer.notices.contains(.searchIncomplete) == extraTerm)
        #expect(world.probes.apple.requests.isEmpty)
    }

    @Test func historyRecoveringDuringFollowUpKeepsOnlyTheOriginalNotice() async throws {
        let world = HistoryWorld()
        let history = world.history
        history.add(entryA, start: askNoon("2026-11-20"), ["SYNTHETIC old lantern"])
        let first = try world.engine(apple: [.text(#"SECRET-FIRST [1 "old lantern"]."#), .finish], recordings: false)
        let opening = try #require(await collect(first.ask("lantern")).turn)
        #expect(opening.answer?.sources.contains(entryA) == true)
        let reads = history.entryReadCount
        world.index.add(askID(10), day: "2026-11-29", ["The deposit is two months."])
        history.set(.importing)
        var later = try world.engine(apple: [.text(#"Two [1 "deposit is two months"]."#), .finish])
        later.importedHistory = ObservedImportedHistory(base: history, onAvailability: {
            history.set(.ready(revision: 2))
        })
        let answer = try #require(await collect(later.ask("deposit", chatID: opening.chatID)).turn?.answer)
        #expect(answer.notices.contains(.historyNotSearched(AskWording.historyImporting)))
        #expect(!answer.notices.contains(.historyNotSearched(AskWording.historyChanged)))
        #expect(history.entryReadCount == reads)
        #expect(answer.sources == [askID(10)])
        #expect(world.probes.apple.requests.count == 2)
        #expect(!sentText(world.probes.apple.requests.last).contains("SECRET-FIRST"))
    }

    @Test func cappedMentionsDoNotMakeAPersonSearchExhaustive() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: askNoon("2026-11-20"),
                          Array(repeating: "Ada", count: ImportedHistoryRetriever.mentionLimit))
        world.history.add(entryB, start: askNoon("2026-11-21"), ["Ada", "lantern"])
        let engine = try world.engine(apple: [.finish], recordings: false)
        let answer = try #require(await collect(engine.ask("lantern", scope: AskScope(person: "Ada"))).turn?.answer)
        #expect(answer.notices.contains(.searchIncomplete))
        #expect(world.probes.apple.requests.isEmpty)
    }

    @Test func aReimportDuringTheFinalPrivacyCheckInvalidatesOfferedText() async throws {
        let world = HistoryWorld()
        world.history.add(entryA, start: askNoon("2026-11-20"), ["SYNTHETIC lantern"])
        // Retrieval reads twice, then the check before offering results begins on the third read.
        world.history.changeOnAvailabilityCall(4)
        let engine = try world.engine(apple: [.finish], unavailable: "Off", recordings: false)
        let answer = try #require(await collect(engine.ask("lantern")).turn?.answer)
        #expect(answer.results.isEmpty)
        #expect(answer.notices.contains(.historyNotSearched(AskWording.historyChanged)))
    }

    @Test func aMarkAddedDuringEntryReadCoversTheOriginalSpan() async {
        let history = MemoryImportedHistory()
        let marks = DayStretchMarks()
        let start = at("2026-11-20T23:55:00Z")
        history.add(entryA, start: start, ["SYNTHETIC"])
        let reader = ObservedImportedHistory(base: history, onEntry: { marks.setStretches([dayStretch("2026-11-21")]) })
        let original = AskSourceProvenance(importedSegment: 0, hash: hashOf(entryA, 0, "SYNTHETIC"),
                                           entrySpan: DateInterval(start: start, duration: 600))
        let retriever = ImportedHistoryRetriever(reader: reader, marks: marks)
        let allowed = await retriever.readingsAllowed([entryA], provenance: [entryA: [original]])
        #expect(history.entryReadCount == 1)
        #expect(!allowed)
    }

    /// A mark can change after the earlier entry was checked but before assembly finishes.
    /// Its words must stay out even when the follow-up only found a recording.
    @Test(arguments: [false, true], [false, true])
    func finalDayMarksAlsoCoverEarlierAnswers(unreadable: Bool, recordingOnly: Bool) async throws {
        let world = HistoryWorld()
        let history = world.history
        let marks = world.marks
        history.add(entryA, start: askNoon("2026-11-20"), ["SYNTHETIC old lantern"])
        let first = try world.engine(apple: [.text(#"SECRET-FIRST [1 "old lantern"]."#), .finish], recordings: false)
        let opening = try #require(await collect(first.ask("lantern")).turn)
        #expect(opening.answer?.sources == [entryA])

        world.index.add(askID(10), day: "2026-11-29", ["The deposit is two months."])
        let reads = history.entryReadCount
        var later = try world.engine(apple: [.text(#"Two [1 "deposit is two months"]."#), .finish])
        later.importedHistory = ObservedImportedHistory(base: history, onAvailability: {
            if history.entryReadCount > reads {
                marks.setStretches(unreadable ? nil : [dayStretch("2026-11-20")])
            }
        })
        let scope = AskScope(dates: recordingOnly ? .last7Days : .allDays)
        let followUp = await collect(later.ask("deposit", scope: scope, chatID: opening.chatID))
        let answer = try #require(followUp.turn?.answer)
        #expect(history.entryReadCount > reads)
        #expect(world.probes.apple.requests.count == 2)
        let request = try #require(world.probes.apple.requests.last)
        let prompt = sentText(request)
        #expect(prompt.contains("lantern"))
        #expect(prompt.contains("deposit is two months"))
        #expect(!prompt.contains("SYNTHETIC old lantern"))
        #expect(!prompt.contains("SECRET-FIRST"))
        #expect(prompt.contains(AskPromptText.answerLeftOut))
        #expect(!ImportedHistorySource.mustStayOnDevice(request.sources))
        #expect(answer.sources == [askID(10)])
        #expect(answer.provenance[entryA] == nil)
        #expect(!answer.notices.contains(.quotesHistory))
        if !recordingOnly {
            let reason: AskNotice = unreadable ? .historyNotSearched(AskWording.historyDaysUnknown) : .historyPrivateLeftOut
            #expect(answer.notices.contains(reason))
        }
    }

    /// Only one of the old and current entry spans crosses midnight. A mark added while checking
    /// another answer must exclude the affected answer alone, without reading either entry again.
    @Test(arguments: [false, true])
    func finalDayCheckKeepsUnaffectedTurns(widerOriginal: Bool) async throws {
        let world = HistoryWorld()
        let history = world.history
        let marks = world.marks
        let start = at("2026-11-20T23:55:00Z")
        let later = askNoon("2026-11-22")
        history.add(entryA, start: start, end: start.addingTimeInterval(widerOriginal ? 60 : 600), ["lantern"])
        history.add(entryB, start: later, ["deposit"])
        func prior(_ id: String, _ position: Int, _ text: String, _ date: Date, _ duration: TimeInterval) -> AskTurn {
            let reading = AskSourceProvenance(importedSegment: 0, hash: hashOf(id, 0, text),
                                              entrySpan: DateInterval(start: date, duration: duration))
            let answer = AskAnswer(id: text, text: "Answer " + text, kind: .model, state: .complete, sources: [id],
                                   provenance: [id: [reading]], answered: date)
            return AskTurn(id: text, chatID: "c", position: position, question: text, scope: AskScope(), asked: date, answer: answer)
        }
        let earlier = [prior(entryA, 0, "lantern", start, widerOriginal ? 600 : 60), prior(entryB, 1, "deposit", later, 60)]
        let turn = AskTurn(id: "t", chatID: "c", position: 2, question: "deposit", scope: AskScope(), asked: later)
        var engine = try world.engine(apple: [.finish])
        engine.importedHistory = ObservedImportedHistory(base: history, onEntry: {
            if history.entryReadCount == 1 { marks.setStretches([dayStretch("2026-11-21")]) }
        })
        let current = ImportedSegment(entryID: entryB, ordinal: 0, segmentHash: hashOf(entryB, 0, "deposit"),
                                      text: "deposit", entryStart: later, entryEnd: later.addingTimeInterval(60))
        let result = await engine.assemble(turn, earlier: earlier, passages: [.imported(current)], revision: 1)
        #expect(history.entryReadCount == 2)
        let messages = result.messages.map(\.text)
        #expect(Array(messages.prefix(4)) == ["lantern", AskPromptText.answerLeftOut, "deposit", "Answer deposit"])
        #expect(result.sources == [entryB])
        #expect(result.provenance[entryA] == nil)
        #expect(result.notices == [.historyPrivateLeftOut])
    }

    /// An earlier answer can rely on a recording that becomes Private while a later entry is read.
    /// Keep the independent history answer, and check that the original recording stays usable without a mark.
    @Test(arguments: [false, true], [false, true])
    func lateRecordingMarksCoverEarlierAnswers(mixed: Bool, markDuringRead: Bool) async throws {
        let world = HistoryWorld()
        let history = world.history
        let marks = world.marks
        let recording = askID(10)
        world.index.add(recording, day: "2026-11-29", ["SYNTHETIC recording about the lantern"])
        if mixed { history.add(entryA, start: askNoon("2026-11-20"), ["old lantern"]) }
        let first = try world.engine(apple: [.text("FIRST-ANSWER"), .finish])
        let opening = try #require(await collect(first.ask("lantern")).turn)
        let original: Set<String> = mixed ? [recording, entryA] : [recording]
        #expect(opening.answer?.sources == original)

        // The second answer is independent of the first. The older imported entry is outside the date scope.
        marks.setRecordings([recording])
        history.add(entryB, start: askNoon("2026-11-28"), ["deposit amount"])
        let scope = AskScope(dates: .last7Days)
        let second = try world.engine(apple: [.text("SECOND-ANSWER"), .finish])
        let middle = try #require(await collect(second.ask("deposit", scope: scope, chatID: opening.chatID)).turn)
        #expect(middle.answer?.sources == [entryB])

        marks.setRecordings([])
        let reads = history.entryReadCount
        let beforeB = reads + (mixed ? 1 : 0)
        var third = try world.engine(apple: [.text("Final"), .finish])
        third.importedHistory = ObservedImportedHistory(base: history, onEntry: {
            if markDuringRead && history.entryReadCount == beforeB { marks.setRecordings([recording]) }
        })
        let followUp = await collect(third.ask("lantern deposit", scope: scope, chatID: opening.chatID))
        let answer = try #require(followUp.turn?.answer)
        #expect(history.entryReadCount == beforeB + 1)
        #expect(world.probes.apple.requests.count == 3)
        #expect(world.probes.offPhoneRequests == 0)
        let request = try #require(world.probes.apple.requests.last)
        let messages = request.messages.map(\.text)
        let expected = markDuringRead ? AskPromptText.answerLeftOut : "FIRST-ANSWER"
        #expect(Array(messages.prefix(4)) == ["lantern", expected, "deposit", "SECOND-ANSWER"])
        #expect(sentText(request).contains("SYNTHETIC recording") == !markDuringRead)
        let sources: Set<String> = markDuringRead ? [entryB] : original.union([entryB])
        #expect(request.sources == .recordings(sources))
        #expect(answer.sources == sources)
        #expect(Set(answer.provenance.keys) == sources)
    }

    @Test func reimportDuringFollowUpDropsTheCurrentStalePassage() async throws {
        let world = HistoryWorld()
        let history = world.history
        history.add(entryA, start: askNoon("2026-11-20"), ["SYNTHETIC old lantern"])
        let first = try world.engine(apple: [.text(#"Earlier [1 "old lantern"]."#), .finish], recordings: false)
        let opening = try #require(await collect(first.ask("lantern")).turn)
        var later = try world.engine(apple: [.text("should never run"), .finish], recordings: false)
        later.importedHistory = ObservedImportedHistory(base: history, onEntry: {
            history.replace(entryA, ordinal: 0, text: "SYNTHETIC changed")
        })
        let answer = try #require(await collect(later.ask("lantern", chatID: opening.chatID)).turn?.answer)
        #expect(history.entryReadCount > 0)
        #expect(answer.kind == .nothingUsable)
        #expect(answer.notices.contains(.historyNotSearched(AskWording.historyChanged)))
        #expect(world.probes.apple.requests.count == 1)
    }
}
