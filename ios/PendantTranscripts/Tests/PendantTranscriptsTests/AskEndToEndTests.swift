import Foundation
import PendantAssistant
import PendantAssistantStore
import PendantModels
import PendantModelsTesting
@testable import PendantTranscripts
import Testing

// Phase 3b-1 end to end: Ask over a real `TranscriptStore` and its FTS5 passage index, the real stored
// Private marks, the real router with a scripted on-device model, and the real `assistant.sqlite3`, as
// KeeperAsk wires them. Chats and stars survive a relaunch and a rebuild of the transcript index; words
// only an older index holds are still found after the upgrade. Synthetic words only.

/// The store's passage reads as the retriever sees them: the test copy of Keeper's `KeeperPassageIndex`.
private struct AskPassageIndex: PassageIndexReading {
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

    static func passage(_ passage: TranscriptPassage) -> IndexedPassage {
        IndexedPassage(recordingID: passage.recordingID, ordinal: passage.ordinal, startOffset: passage.startOffset,
                       endOffset: passage.endOffset, day: passage.day, date: passage.date, text: passage.text, hash: passage.hash,
                       sourceRevision: passage.sourceRevision, version: passage.version, span: passage.span)
    }
}

/// Each recording's source as its saved JSON says now: the test copy of Keeper's `KeeperTranscriptSources`.
private struct AskSources: TranscriptSourceReader {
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

/// Phrase search over the store: the test copy of Keeper's `KeeperPhraseSearch`.
private struct AskStorePhrases: PhraseSearching {
    let store: TranscriptStore

    func phrase(_ text: String, limit: Int) async throws -> [PhraseHit] {
        try await store.search(text, limit: limit).map {
            PhraseHit(recordingID: $0.recordingID, offset: $0.offsetSeconds, snippet: $0.snippet)
        }
    }

    func hasIndexOnlyRecordings() async throws -> Bool {
        try await store.hasCarriedOverRecordings()
    }
}

private func askPage(_ number: UInt32) -> String { "dev:1:e1:\(number):0" }

private let askOnlyApple = """
    { "schema": 1, "monthlyBudgetUSD": 0,
      "providers": [
        { "id": "apple", "kind": "apple-foundation-models", "name": "Apple on device",
          "models": [{ "id": "system", "name": "Apple on-device model", "context": 4096, "maxOutput": 512, "json": "object" }] } ],
      "routes": { "ask": ["apple/system"] } }
    """

/// A transcript store, an Assistant Library with its Ask history, and the engine over them, as Keeper wires
/// them, with a scripted on-device model.
private struct AskWorld {
    let folder: URL
    let transcripts: URL
    let support: URL
    let store: TranscriptStore
    let library: AssistantLibrary
    let archive = ArchivePageIndex()
    let probe = ScriptProbe()

    init(folder: URL? = nil) throws {
        let root = try folder ?? temporaryDirectory()
        self.folder = root
        transcripts = root.appending(path: "transcripts", directoryHint: .isDirectory)
        support = root.appending(path: "support", directoryHint: .isDirectory)
        store = try TranscriptStore(directory: transcripts, timeZone: .gmt)
        library = AssistantLibrary(support: support)
    }

    var marks: StoredPrivacyMarks { StoredPrivacyMarks(library: library, transcripts: AskSources(store: store), archive: archive) }
    var index: AskPassageIndex { AskPassageIndex(store: store) }

    func history() -> AssistantStore { AssistantStore(support: support, now: { faultDate("2026-12-05T12:00:00Z") }) }

    func engine(_ reply: String, history: AssistantStore) throws -> AskEngine {
        let catalog = try ModelCatalog.resolve(defaults: Data(askOnlyApple.utf8), user: nil)
        let probe = probe
        let factory: ProviderFactory = { spec in ScriptedModelProvider(spec: spec, script: [.text(reply), .finish], probe: probe) }
        let factories = Dictionary(uniqueKeysWithValues: ProviderKind.known.map { ($0, factory) })
        let router = ModelRouter(registry: ModelRegistry(catalog: catalog, factories: factories),
                                 state: RoutingState(policies: [.ask: .onDeviceOnly]))
        let now = faultDate("2026-12-05T12:00:00Z")
        return AskEngine(retriever: PassageRetriever(index: index, marks: marks, now: { now }), model: OnDeviceAskModel(router: router),
                         history: history, phrases: AskStorePhrases(store: store), now: { now })
    }

    func stars(_ history: AssistantStore) -> AskStars { AskStars(history: history, index: index, marks: marks) }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

private func finished(_ run: AskRun) async -> AskTurn? {
    for await _ in run.events {}
    return await run.finished()
}

/// Chats, answers with their citations, and stars are kept across a relaunch and a rebuild of the
/// transcript index, and a star still reads its passage's text after the rebuild.
@Test func askHistoryAndStarsSurviveARelaunchAndATranscriptIndexRebuild() async throws {
    let world = try AskWorld()
    defer { world.remove() }
    try await world.store.save(faultWords(askPage(10), "Synthetic notes: the lantern budget is ninety coins.",
                                          at: faultDate("2026-12-01T12:00:00Z")))
    try await world.store.save(faultWords(askPage(20), "We raised the lantern budget to one hundred coins.",
                                          at: faultDate("2026-12-03T12:00:00Z")))
    let history = world.history()
    // The index ranks the two passages itself, so the reply quotes each under both numbers; the quotes that
    // don't match their passage are dropped.
    let engine = try world.engine(#"Ninety [1 "lantern budget is ninety"] [2 "lantern budget is ninety"], then one hundred "#
                                  + #"[1 "raised the lantern budget"] [2 "raised the lantern budget"]."#, history: history)
    let turn = try #require(await finished(engine.ask("What is the lantern budget?", scope: AskScope(dates: .last7Days))))
    let answer = try #require(turn.answer)
    #expect(Set(answer.citations.map(\.recordingID)) == [askPage(10), askPage(20)])
    #expect(answer.citations.count == 2)
    #expect(answer.destination?.chip == "On device · Apple on-device model")
    #expect(world.probe.requests.count == 1)
    try await world.stars(history).star(try #require(answer.citations.first { $0.recordingID == askPage(10) }))

    // A rebuild of the transcript index (as after an upgrade or a damaged index) leaves Ask's history alone.
    try await world.store.rebuild()
    let relaunched = try AskWorld(folder: world.folder)
    let reopened = relaunched.history()
    #expect(try await reopened.chats().map(\.id) == [turn.chatID])
    #expect(try await reopened.turn(turn.id) == turn)
    let listed = try await relaunched.stars(reopened).list()
    #expect(listed.map(\.content) == [.text("Synthetic notes: the lantern budget is ninety coins.")])
    #expect(listed.first?.link == PassageLink(recordingID: askPage(10), offset: 0))
    #expect(FileManager.default.fileExists(atPath: reopened.url.path))
    // Ask's history lives in Assistant Library, beside the marks, never in the transcript folder.
    #expect(!(FileManager.default.subpaths(atPath: world.transcripts.path) ?? []).contains { $0.contains("assistant") })

    // Now Private: the star shows its time only.
    try relaunched.library.setPrivate(true, recording: askPage(10))
    #expect(try await relaunched.stars(reopened).list().map(\.content) == [.privateTimeOnly])
}

/// `main`'s index, with words only it holds for a Keeper recording (no JSON, so no passage): after the
/// upgrade, Ask's passage retrieval can't see them, and its phrase search still offers them, through the
/// shared source check. Once that recording is Private, they are left out.
@Test func indexOnlyWordsAreStillFoundByAskAfterTheUpgrade() async throws {
    let folder = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let transcripts = folder.appending(path: "transcripts", directoryHint: .isDirectory)
    try await seedMainLibraryWithKeeperIDs(transcripts)
    let world = try AskWorld(folder: folder)
    #expect(try await world.store.search("ghostly orchard").map(\.recordingID) == [askPage(30)])
    #expect(try await world.store.carriedOverRecordings() == [askPage(30)])
    #expect(try await world.store.passages(matchingAny: ["ghostly"]).passages.isEmpty)

    let history = world.history()
    let engine = try world.engine("unused", history: history)
    let answer = try #require(await finished(engine.ask("ghostly orchard")).flatMap(\.answer))
    #expect(answer.kind == .nothingFound)
    #expect(answer.results.map(\.recordingID) == [askPage(30)])
    #expect(answer.results.first?.text.contains("orchard") == true)
    #expect(world.probe.requests.isEmpty)
    // Two words that are not next to each other are still found, word by word.
    let apart = try #require(await finished(engine.ask("orchard ghostly")).flatMap(\.answer))
    #expect(apart.results.map(\.recordingID) == [askPage(30)])

    try world.library.setPrivate(true, recording: askPage(30))
    let hidden = try #require(await finished(engine.ask("ghostly orchard")).flatMap(\.answer))
    #expect(hidden.results.isEmpty)
    // Every phrase match was read and is Private now.
    #expect(hidden.kind == .allMatchesPrivate)
    #expect(!String(describing: hidden).contains("orchard synthetic"))
}

/// Review round 1 of PR #58 (P3): the passage index's only match for "amber" is page 10, now Private; page 30
/// was carried over (no passages) and holds "orchard". Ask offers page 30 and never claims every match is Private.
@Test func aPrivatePassageMatchDoesNotHideAnAllowedCarriedOverRecording() async throws {
    let folder = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try await seedMainLibraryWithKeeperIDs(folder.appending(path: "transcripts", directoryHint: .isDirectory))
    let world = try AskWorld(folder: folder)
    #expect(try await world.store.carriedOverRecordings() == [askPage(30)])
    try world.library.setPrivate(true, recording: askPage(10))
    let engine = try world.engine("unused", history: world.history())
    let answer = try #require(await finished(engine.ask("amber orchard")).flatMap(\.answer))
    #expect(answer.kind != .allMatchesPrivate)
    #expect(answer.results.map(\.recordingID) == [askPage(30)])
    #expect(answer.notices.contains(.privateLeftOut))
    #expect(!String(describing: answer).contains("Amber lantern"))
    #expect(world.probe.requests.isEmpty)
}

/// `seedMainLibrary` with Keeper recording IDs: alpha (page 10) and bravo (page 20) in JSON, and page 30's
/// words only in `main`'s index.
private func seedMainLibraryWithKeeperIDs(_ library: URL) async throws {
    let store = try TranscriptStore(directory: library, timeZone: .gmt)
    try await store.save(faultWords(askPage(10), "Amber lantern synthetic words.", at: faultDate("2026-12-01T12:00:00Z")))
    try await store.save(faultWords(askPage(20), "Cobalt harbor synthetic words.", at: faultDate("2026-12-02T12:00:00Z")))
    let database = library.appending(path: "transcript-search.sqlite3")
    try FileManager.default.removeItem(at: database)
    let db = try SQLiteDatabase(url: database)
    try db.execute("CREATE TABLE recordings (id TEXT NOT NULL UNIQUE, revision TEXT)")
    try db.execute("""
        CREATE TABLE transcript_days (
            recording_id TEXT NOT NULL,
            day TEXT NOT NULL,
            PRIMARY KEY (recording_id, day)
        )
        """)
    try db.execute("CREATE INDEX days_by_date ON transcript_days (day)")
    try db.execute("CREATE VIRTUAL TABLE transcript_fts USING fts5(body, anchors UNINDEXED, tokenize='unicode61')")
    try db.execute("CREATE VIRTUAL TABLE summary_fts USING fts5(day UNINDEXED, body, tokenize='unicode61')")
    let rows: [(String, String, String)] = [(askPage(10), "2026-12-01", "Amber lantern synthetic words."),
                                            (askPage(20), "2026-12-02", "Cobalt harbor synthetic words."),
                                            (askPage(30), "2026-12-03", "Ghostly orchard synthetic words.")]
    for (id, day, body) in rows {
        try db.execute("INSERT INTO recordings (id) VALUES (?)", [id])
        try db.execute("INSERT INTO transcript_days (recording_id, day) VALUES (?, ?)", [id, day])
        try db.execute("""
            INSERT INTO transcript_fts (rowid, body, anchors)
            SELECT rowid, ?, '[{"byteOffset":0,"seconds":0}]' FROM recordings WHERE id = ?
            """, [body, id])
    }
    try Data("3 GMT".utf8).write(to: library.appending(path: ".transcript-projections"))
}
