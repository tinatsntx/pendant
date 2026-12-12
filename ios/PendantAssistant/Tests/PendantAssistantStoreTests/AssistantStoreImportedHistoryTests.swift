#if canImport(SQLite3)
import Foundation
import PendantAssistant
@testable import PendantAssistantStore
import PendantModels
import Testing

// Phase 6a-4 (docs/keeper-ai-design.md §23): an Ask answer that quotes imported Limitless history is stored in the
// existing tables and columns, with no schema change, and reads back exactly: its citation still opens the exact entry
// segment, its readings keep the segment and hash a follow-up judges it by, and its offered results and notices keep
// their history fields. Answers stored before 6a-4 read back as before. Synthetic data only. macOS (SQLite3).

private let entry = ImportedHistorySource.prefix + String(repeating: "c3", count: 32)

@Test func anAnswerQuotingImportedHistorySurvivesARelaunch() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    let span = DateInterval(start: storeDate(5), duration: 600)
    let imported = AskCitation(number: 1, recordingID: entry, ordinal: 3, startOffset: 0, endOffset: 0, date: storeDate(6),
                               quote: "lantern budget was ninety", passageHash: "segment-hash-3", recordingRevision: nil,
                               sourceVersion: ImportedHistorySource.namespace)
    let recording = storeCitation(2, "dev:1:e1:20:0", quote: "raised the lantern budget")
    let result = AskSearchResult(imported: ImportedSegment(entryID: entry, ordinal: 4, segmentHash: "segment-hash-4", text: "Offered words",
                                                           entryStart: span.start, entryEnd: span.end, start: storeDate(7)))
    let answer = AskAnswer(id: "a-hist", text: "Ninety [1], then one hundred [2].", kind: .model, state: .complete,
                           citations: [imported, recording],
                           notices: [.quotesHistory, .historyPrivateLeftOut, .historyNotSearched(AskWording.historyImporting)],
                           destination: storeDestination, sources: [entry, "dev:1:e1:20:0"],
                           provenance: [entry: [AskSourceProvenance(importedSegment: 3, hash: "segment-hash-3", entrySpan: span),
                                                AskSourceProvenance(importedSegment: 5, hash: "segment-hash-5", entrySpan: span)],
                                        "dev:1:e1:20:0": [AskSourceProvenance(revision: "20:22:1", version: "v2", span: nil)]],
                           results: [result], answered: storeDate(110))
    let chat = AskChat(id: "chat-hist", title: "Lantern budget", created: storeDate(100), updated: storeDate(100))
    let question = AskTurn(id: "q-hist", chatID: chat.id, position: 0, question: "What was the lantern budget?", scope: AskScope(),
                           asked: storeDate(100))
    try await store.addQuestion(question, newChat: chat)
    try await store.saveAnswer(answer, forTurn: question.id)
    await store.close()

    let relaunched = AssistantStore(support: support)
    let read = try #require(try await relaunched.turn(question.id)?.answer)
    #expect(read == answer)
    let link = try #require(read.citations.first?.historyLink)
    #expect(link.entryID == entry && link.segment == 3 && link.segmentHash == "segment-hash-3")
    #expect(read.citations.first?.sourceLink == .history(link))
    #expect(read.citations.last?.sourceLink == .recording(recording.link))
    #expect(read.provenance[entry]?.map(\.segment) == [3, 5])
    #expect(read.results.first?.sourceLink == AskHistoryLink(entryID: entry, segment: 4, segmentHash: "segment-hash-4").map(AskSourceLink.history))
}

/// A row written by a build before 6a-4 (no history fields in its JSON) reads back with recording links only.
@Test func answersStoredBefore6a4ReadBackUnchanged() async throws {
    let support = try storeTemporaryDirectory()
    let store = AssistantStore(support: support)
    try await StoreSeed.fill(store)
    await store.close()
    let db = try StoreDatabase(url: storeFile(support), create: false)
    try db.execute("UPDATE messages SET provenance = ?, results = ? WHERE id = 'a1'",
                   [.text(#"{"dev:1:e1:10:0":[{"revision":"10:12:3","version":"v1","untrusted":false}]}"#),
                    .text(#"[{"recordingID":"dev:1:e1:30:0","offset":30,"text":"Try the early ferry."}]"#)])
    let read = try #require(try await AssistantStore(support: support).turn("q1")?.answer)
    #expect(read.provenance["dev:1:e1:10:0"]?.first?.segment == nil)
    #expect(read.provenance["dev:1:e1:10:0"]?.first?.revision == "10:12:3")
    #expect(read.results.first?.segment == nil)
    #expect(read.results.first?.sourceLink == .recording(PassageLink(recordingID: "dev:1:e1:30:0", offset: 30)))
    #expect(read.citations.allSatisfy { $0.sourceLink == .recording($0.link) })
}
#endif
