import Foundation
import PendantModels
import Testing

// Round 16 review of PR #28 at 5be6cfb (Gemini): an ID whose packet is `PagePosition.endOfPage` names
// no recording range, so it names no recording, and is Private with or without marks. A recording ID
// with no transcript source is still judged by its ID, as on `main`: public while nothing is marked.
// Synthetic data only.

@Test func anIDNamesARecordingExactlyWhenItMakesARange() {
    let ids = ["dev:1:e1:10:0", "dev:1:e1:10:4294967294", "dev:1:e1:10:4294967295", "dev:4294967295:e1:4294967295:0",
               "dev:1:e1:10:4294967296", "dev:1:e1:10:-1", "dev:1:e1:10:01", "dev:1:e1:10", "rec-A"]
    for id in ids {
        #expect(PrivateMarkSet.isRecordingID(id) == (RecordingRange(recordingID: id) != nil), "\(id)")
    }
    #expect(!PrivateMarkSet.isRecordingID("dev:1:e1:10:\(PagePosition.endOfPage)"))
    #expect(PrivateMarkSet.isRecordingID("dev:1:e1:10:\(PagePosition.endOfPage - 1)"))
}

@Test func anIDWithNoRangeIsPrivateEvenWithNoMarks() async throws {
    let id = "dev:1:e1:10:0", end = "dev:1:e1:10:\(PagePosition.endOfPage)"
    let sound = try #require(TranscriptSource.checked(recordingID: id, audio: nil, revision: "10:12:3", span: nil, version: "v"))
    #expect(!sound.untrusted)
    #expect(TranscriptSource.checked(recordingID: end, audio: nil, revision: nil, span: nil, version: "v") == nil)

    // The check itself, with no marks: an ID with no range is Private; a recording ID, with a sound
    // source or none, may leave, as on `main`.
    let none = PrivateMarkSet()
    #expect(StoredPrivacyMarks.privateRecordings(among: [end], marks: none, sources: [:], clock: nil) == [end])
    #expect(StoredPrivacyMarks.privateRecordings(among: [id], marks: none, sources: [:], clock: nil).isEmpty)
    #expect(StoredPrivacyMarks.privateRecordings(among: [id], marks: none, sources: [id: sound], clock: nil).isEmpty)
    var marked = PrivateMarkSet()
    marked.mark(try #require(RecordingRange(recordingID: "dev:1:e1:40:0")))
    #expect(StoredPrivacyMarks.privateRecordings(among: [end], marks: marked, sources: [:], clock: nil) == [end])

    let support = FileManager.default.temporaryDirectory.appending(path: "round16-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support, privacyEpoch: PrivacyEpoch())
    // Looked up: the end-of-page ID is no recording ID, so it is Private.
    let lookedUp = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([id: sound]), archive: ArchivePageIndex())
    #expect(await lookedUp.privateRecordings(among: [end]) == [end])
    #expect(await lookedUp.privateRecordings(among: [id]).isEmpty)
    let missing = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
    #expect(await missing.privateRecordings(among: [id]).isEmpty)
    // From snapshots: the end-of-page ID is Private whatever snapshot it comes with.
    #expect(await missing.privateRecordings(among: [id, end], snapshots: [:]) == [end])
    #expect(await missing.privateRecordings(among: [id, end], snapshots: [id: sound, end: sound]) == [end])
}
