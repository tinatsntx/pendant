import Foundation
@testable import PendantModels
import Testing

// Round 17 review of PR #28 at 4c95201 (Gemini). A source never vouches for an ID that is not a
// recording ID: the check itself makes such an ID Private, with or without marks. A marks file with
// an unescaped control character in a string is refused before decoding, so every recording is
// treated as Private on every platform. Synthetic data only.

@Test func aSourceNeverVouchesForAnIDThatNamesNoRecording() throws {
    let id = "dev:1:e1:10:0", end = "dev:1:e1:10:\(PagePosition.endOfPage)"
    let sound = try #require(TranscriptSource.checked(recordingID: id, audio: nil, revision: "10:12:3", span: nil, version: "v"))
    #expect(!sound.untrusted)
    let sources = [id: sound, end: sound, "rec-A": sound]

    let none = PrivateMarkSet()
    #expect(StoredPrivacyMarks.privateRecordings(among: [id, end, "rec-A"], marks: none, sources: sources, clock: nil) == [end, "rec-A"])
    var marked = PrivateMarkSet()
    marked.mark(try #require(RecordingRange(recordingID: "dev:1:e1:40:0")))
    #expect(StoredPrivacyMarks.privateRecordings(among: [id, end, "rec-A"], marks: marked, sources: sources, clock: nil) == [end, "rec-A"])
}

@Test func aMarksFileWithARawControlCharacterIsRefusedAndEverythingIsPrivate() async throws {
    let support = FileManager.default.temporaryDirectory.appending(path: "round17-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support, privacyEpoch: PrivacyEpoch())
    try library.setPrivate(true, range: try #require(RecordingRange(recordingID: "dev:1:e1:40:0")))
    let url = library.directory.appending(path: AssistantLibrary.privateMarksName)
    let good = try String(decoding: Data(contentsOf: url), as: UTF8.self)
    #expect(AssistantLibrary.loadProblem(Data(good.utf8)) == nil)
    #expect(try !library.loadPrivateMarks().isEmpty)

    // The same file with a raw U+0001, U+0009 or U+001F inside a string is refused; escaped, it is not
    // a control character in the text, so the check passes it to the decoder as before.
    for raw in ["\u{01}", "\u{09}", "\u{1F}"] {
        let bad = good.replacingOccurrences(of: "\"e1\"", with: "\"e1\(raw)\"")
        try #require(bad != good)
        #expect(AssistantLibrary.hasRawControlCharacter(in: bad))
        #expect(AssistantLibrary.loadProblem(Data(bad.utf8)) != nil)
        try Data(bad.utf8).write(to: url)
        #expect(throws: AssistantLibraryError.self) { try library.loadPrivateMarks() }
        let marks = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        #expect(await marks.privateRecordings(among: ["dev:1:e1:10:0", "dev:2:e1:3:0"]) == ["dev:1:e1:10:0", "dev:2:e1:3:0"])
    }
    #expect(!AssistantLibrary.hasRawControlCharacter(in: #"{"a":"x\u0001\t\\\"y","b":"\n"}"#))
    #expect(AssistantLibrary.hasRawControlCharacter(in: "{\"a\":\"x\ny\"}"))
    // Whitespace between tokens is not inside a string.
    #expect(!AssistantLibrary.hasRawControlCharacter(in: "{\n\t\"a\" :\r\n1}"))
}
