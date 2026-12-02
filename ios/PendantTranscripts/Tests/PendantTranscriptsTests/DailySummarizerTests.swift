import Foundation
@testable import PendantTranscripts
import Testing

private actor SyntheticSummaryModel: DailySummaryModel {
    struct Call { let text: String; let reducing: Bool }
    private(set) var calls: [Call] = []
    let answer: String
    init(_ answer: String = "Synthetic daily note") { self.answer = answer }
    func summarize(_ material: String, reducing: Bool) async throws -> String {
        calls.append(Call(text: material, reducing: reducing))
        return answer
    }
}

private struct FailingModel: DailySummaryModel {
    let cancelled: Bool
    func summarize(_ material: String, reducing: Bool) async throws -> String {
        if cancelled { throw CancellationError() }
        throw CocoaError(.coderInvalidValue)
    }
}

@Test func mapReduceBoundsEveryPromptAndReadsEveryPassage() async throws {
    let model = SyntheticSummaryModel(String(repeating: "摘要", count: 35))
    let huge = String(repeating: "灯", count: 80) + "END"
    let passages = [huge] + (0..<7).map { String(repeating: "note\($0) ", count: 8) }
    let note = try await DailySummarizer(model: model, byteBudget: 64).summarize(passages)
    let calls = await model.calls
    #expect(note.engine == .foundationModels)
    #expect(calls.allSatisfy { $0.text.utf8.count <= 64 })
    #expect(calls.filter(\.reducing).count > 1)
    #expect(calls.last?.reducing == true)
    let mapped = calls.filter { !$0.reducing }.map(\.text).joined()
    #expect(mapped.contains(huge))
    for index in 0..<7 { #expect(mapped.contains("note\(index)")) }
}

@Test func deterministicFallbackUsesExplicitActionsDecisionsAndNames() async throws {
    let passages = ["We approved the lantern design. Ask Mira about the lantern.", "Mira will test the lantern."]
    let summarizer = DailySummarizer(model: nil)
    let note = try await summarizer.summarize(passages)
    #expect(try await summarizer.summarize(passages) == note)
    #expect(note.engine == .extractive)
    #expect(note.text.contains("Decisions: We approved the lantern design"))
    #expect(note.text.contains("Action items: Mira will test the lantern"))
    #expect(note.text.contains("People mentioned: Mira"))
    #expect(try await DailySummarizer(model: FailingModel(cancelled: false)).summarize(passages) == note)
    await #expect(throws: CancellationError.self) {
        try await DailySummarizer(model: FailingModel(cancelled: true)).summarize(passages)
    }
}

@Test func summaryRegeneratesSearchAndMarkdownOnlyForChangedDays() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try TranscriptStore(directory: directory, timeZone: .gmt)
    let start = try #require(ISO8601DateFormatter().date(from: "2026-12-01T23:59:58Z"))
    func transcript(_ first: String) -> Transcript {
        Transcript(recordingID: "synthetic", recordingStart: start,
                   segments: [.init(startOffset: 0, endOffset: 1, text: first),
                              .init(startOffset: 4, endOffset: 5, text: "Second day unchanged.")],
                   engine: .speechRecognizer, localeIdentifier: "en_US")
    }
    let day = "2026-12-01", next = "2026-12-02"
    let firstFile = directory.appending(path: "transcripts/\(day).md")
    let secondFile = directory.appending(path: "transcripts/\(next).md")
    try await store.save(transcript("Old source."))
    let model = SyntheticSummaryModel("Synthetic prism result")
    let summarizer = DailySummarizer(model: model)
    try await summarizer.regenerateChangedDays(in: store)
    let firstMarkdown = try String(contentsOf: firstFile, encoding: .utf8)
    #expect(firstMarkdown.hasPrefix("# \(day)\n\n## Summary\n\n_Apple Foundation Models (on device)_"))
    #expect(firstMarkdown.contains("Synthetic prism result\n\n## Passages\n\n**23:59:58** Old source."))
    #expect(try await store.searchSummaries("prism result").map(\.day) == [next, day])
    #expect(try await store.searchSummaries("prism OR result").isEmpty)
    #expect(try await store.daysWithSummaries() == [next, day])
    try await summarizer.regenerateChangedDays(in: store)
    #expect(await model.calls.count == 2)

    let oldSnapshot = try await store.transcriptDay(day)
    let unchanged = try Data(contentsOf: secondFile)
    try await store.save(transcript("New lantern design."))
    #expect(try await store.daysNeedingSummary() == [day])
    #expect(try await store.searchSummaries("prism result").map(\.day) == [next])
    #expect(try !String(contentsOf: firstFile, encoding: .utf8).contains("Synthetic prism"))
    let stale = try #require(oldSnapshot.summary)
    #expect(try await !store.saveSummary(stale, for: oldSnapshot))
    try await DailySummarizer(model: nil).regenerateChangedDays(in: store)
    #expect(try Data(contentsOf: secondFile) == unchanged)
    let regenerated = try String(contentsOf: firstFile, encoding: .utf8)
    #expect(regenerated.components(separatedBy: "## Summary").count == 2)
    #expect(regenerated.contains("_Extractive (on device)_"))
    #expect(regenerated.contains("New lantern design"))
    #expect(try await store.transcriptDay(next).passages.first?.offset == 4)

    // Simulate interruption after the summary JSON commit and before projection repair.
    try FileManager.default.removeItem(at: directory.appending(path: ".transcript-projections"))
    try FileManager.default.removeItem(at: firstFile)
    let reopened = try TranscriptStore(directory: directory, timeZone: .gmt)
    #expect(try await reopened.searchSummaries("lantern design").map(\.day) == [day])
    #expect(try String(contentsOf: firstFile, encoding: .utf8) == regenerated)
    #expect(try await reopened.daysNeedingSummary().isEmpty)
    await #expect(throws: CocoaError.self) { try await reopened.transcriptDay("../escape") }
}
