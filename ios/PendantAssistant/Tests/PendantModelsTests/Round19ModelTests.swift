import Foundation
@testable import PendantModels
import Testing

// Review of PR #28 at 7dd4031 (Codex finding 3). An escape JSON does not allow, in a key, sends Swift
// 6.0's decoder to a `try!` that nothing can catch, so a damaged file would stop Keeper at every launch.
// The files this release adds (the Private marks, the Shortcuts settings and the AI notes) are refused
// before any decoder sees them. For the marks, every recording is then Private. Synthetic data only.

/// Escapes JSON does not allow, as they appear between a string's quotes.
private let badEscapes: [String] = [
    #"\q"#, #"\'"#, #"\0"#, #"\x41"#, #"\U0041"#, #"\a"#, #"\ "#, #"\u"#, #"\u1"#, #"\u12"#, #"\u123"#,
    #"\uZZZZ"#, #"\u12G4"#, #"\u+123"#, #"\u-123"#, #"\u 123"#, #"\uD800"#, #"\uD800\u0041"#, #"\uD800x"#,
    #"\uDBFF\uDBFF"#, #"\uD83D\n"#, #"\uDC00"#, #"\uDFFF"#, #"ok\uDE00ok"#,
]

/// Files cut short inside a string or an escape.
private let truncated: [String] = [
    #"{"\"#, #"{"a":"\"#, #"{"a":"\u"#, #"{"a":"\u00"#, #"{"a":"\uD83D"#, #"{"a":"\uD83D\"#, #"{"a":"\uD83D\uDE"#,
    #"{"\uD83D\u"#, #"{"\u12"#, #"{"a":"abc"#,
]

private func library() throws -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round19-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support, privacyEpoch: PrivacyEpoch()), support)
}

/// The text with a bad escape in a new key, or in a new value, at the start of its top-level object.
private func damaged(_ text: String, escape: String, inKey: Bool) -> String {
    let insert = inKey ? #"{"k\#(escape)":0,"# : #"{"k":"\#(escape)","#
    guard let brace = text.firstIndex(of: "{") else { return insert }
    return text.replacingCharacters(in: brace...brace, with: insert)
}

@Test func everyBadEscapeIsRefusedInAKeyOrAValue() {
    let base = #"{"schema":1,"getTranscriptsWithoutAsking":false}"#
    for escape in badEscapes {
        for inKey in [true, false] {
            let text = damaged(base, escape: escape, inKey: inKey)
            #expect(AssistantLibrary.stringEscapeProblem(in: text) != nil, "\(text)")
            #expect(AssistantLibrary.strictLoadProblem(Data(text.utf8)) != nil, "\(text)")
        }
    }
    for text in truncated {
        #expect(AssistantLibrary.strictLoadProblem(Data(text.utf8)) != nil, "\(text)")
    }
}

@Test func legitimateEscapesStillDecode() throws {
    let text = #"{"k\"\\\/\b\f\n\r\t\u00e9\uD83D\uDE00":"v\"\\\/\b\f\n\r\t\u00E9\ud83d\ude00","plain":"a\/b"}"#
    #expect(AssistantLibrary.stringEscapeProblem(in: text) == nil)
    #expect(AssistantLibrary.strictLoadProblem(Data(text.utf8)) == nil)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String])
    #expect(object["k\"\\/\u{08}\u{0C}\n\r\té😀"] == "v\"\\/\u{08}\u{0C}\n\r\té😀")
    // Backslashes and quotes outside strings are left to the decoder, and a quote inside a string ends it
    // only when not escaped.
    #expect(AssistantLibrary.stringEscapeProblem(in: #"{"a":["\\",  "\"", 1]}"#) == nil)
}

@Test func aMarksFileWithABadEscapeIsRefusedAndEverythingIsPrivate() async throws {
    let (library, support) = try library()
    defer { try? FileManager.default.removeItem(at: support) }
    try library.setPrivate(true, range: try #require(RecordingRange(recordingID: "dev:1:e1:40:0")))
    let url = library.directory.appending(path: AssistantLibrary.privateMarksName)
    let good = try String(decoding: Data(contentsOf: url), as: UTF8.self)
    let marks = try library.loadPrivateMarks()
    #expect(!marks.isEmpty)
    // Legitimate escapes for the same text decode to the same marks.
    let escaped = good.replacingOccurrences(of: "\"e1\"", with: #""\u0065\u0031""#)
    try #require(escaped != good)
    try Data(escaped.utf8).write(to: url)
    #expect(try library.loadPrivateMarks() == marks)

    let ids: Set<String> = ["dev:1:e1:10:0", "dev:2:e1:3:0"]
    for text in badEscapes.flatMap({ [damaged(good, escape: $0, inKey: true), damaged(good, escape: $0, inKey: false)] })
        + truncated.map({ String(good.prefix(20)) + $0 }) {
        try Data(text.utf8).write(to: url)
        #expect(throws: AssistantLibraryError.self, "\(text)") { try library.loadPrivateMarks() }
        let stored = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        #expect(await stored.privateRecordings(among: ids) == ids, "\(text)")
    }
}

@Test func theShortcutsSettingsAndAINotesRefuseABadEscape() throws {
    let (library, support) = try library()
    defer { try? FileManager.default.removeItem(at: support) }
    try library.setShortcutsGetTranscriptsWithoutAsking(true)
    let note = AINote(day: "2026-12-01", title: "A \"quoted\" title", text: "Line one\nhttps://example.invalid/path\t😀 \\ done",
                      source: "Shortcuts", created: Date(timeIntervalSince1970: 1_796_126_400))
    try library.addAINote(note)
    // JSONEncoder writes `\/`, `\n`, `\t`, `\"` and `\\`: all are allowed.
    #expect(try library.loadShortcutSettings().getTranscriptsWithoutAsking)
    #expect(try library.loadAINotes().map(\.text) == [note.text])

    for name in [AssistantLibrary.shortcutSettingsName, AssistantLibrary.aiNotesName] {
        let url = library.directory.appending(path: name)
        let good = try String(decoding: Data(contentsOf: url), as: UTF8.self)
        for escape in badEscapes {
            for inKey in [true, false] {
                try Data(damaged(good, escape: escape, inKey: inKey).utf8).write(to: url)
                if name == AssistantLibrary.shortcutSettingsName {
                    #expect(throws: AssistantLibraryError.self) { try library.loadShortcutSettings() }
                } else {
                    #expect(throws: AssistantLibraryError.self) { try library.loadAINotes() }
                }
            }
        }
        try Data(good.utf8).write(to: url)
    }
    #expect(try library.loadAINotes().map(\.text) == [note.text])
}
