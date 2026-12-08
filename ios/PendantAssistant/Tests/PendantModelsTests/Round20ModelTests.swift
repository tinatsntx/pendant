import Foundation
@testable import PendantModels
import Testing

// Review of PR #28 at 808ec7d (Codex findings 2 and 3). Every JSON file this release adds or newly reads
// goes through one loader (`SafeJSON`): UTF-8 only, a strict scan, then exactly the checked bytes are
// decoded. A file in another encoding is refused, so the check and the decoder never read the same bytes
// as different text, and a damaged usage ledger or activity log can never reach the decoder's `try!`.
// Synthetic data only.

private let price = ModelPrice(input: 2, output: 10)

private func library() -> (AssistantLibrary, URL) {
    let support = FileManager.default.temporaryDirectory.appending(path: "round20-\(UUID().uuidString)", directoryHint: .isDirectory)
    return (AssistantLibrary(support: support, privacyEpoch: PrivacyEpoch()), support)
}

/// The text in every encoding other than UTF-8, with and without a byte-order mark.
private func otherEncodings(_ text: String) -> [(String, Data)] {
    [
        ("UTF-32LE with BOM", Data([0xFF, 0xFE, 0x00, 0x00]) + text.data(using: .utf32LittleEndian)!),
        ("UTF-32BE with BOM", Data([0x00, 0x00, 0xFE, 0xFF]) + text.data(using: .utf32BigEndian)!),
        ("UTF-16BE with BOM", Data([0xFE, 0xFF]) + text.data(using: .utf16BigEndian)!),
        ("UTF-16LE with BOM", Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!),
        ("UTF-32LE", text.data(using: .utf32LittleEndian)!),
        ("UTF-32BE", text.data(using: .utf32BigEndian)!),
        ("UTF-16LE", text.data(using: .utf16LittleEndian)!),
        ("UTF-16BE", text.data(using: .utf16BigEndian)!),
    ]
}

/// Damage that reaches the decoder's `try!` or would be read two ways: bad escapes in a key and in a
/// value, a lone surrogate, a raw control character and a repeated key.
private let damage: [String] = [
    #"{"k\q":0,"#, #"{"k":"\q","#, #"{"k\uZZZZ":0,"#, #"{"k\uD800":0,"#, #"{"k\uDC00x":0,"#,
    "{\"k\u{01}\":0,", #"{"k":0,"k":1,"#,
]

private func damaged(_ text: String, with insert: String) -> String {
    guard let brace = text.firstIndex(of: "{") else { return insert }
    return text.replacingCharacters(in: brace...brace, with: insert)
}

@Test func everyOtherEncodingIsRefusedEvenWhenItsTextIsGood() {
    for text in [#"{"schema":1,"getTranscriptsWithoutAsking":true}"#, #"{"k\q":0,"schema":1}"#] {
        for (name, data) in otherEncodings(text) {
            #expect(SafeJSON.problem(data) != nil, "\(name): \(text)")
            #expect(throws: SafeJSON.Refusal.self, "\(name)") { try SafeJSON.checked(data) }
        }
    }
}

@Test func utf8IsDecodedFromExactlyTheCheckedBytes() throws {
    let text = #"{"schema":1,"getTranscriptsWithoutAsking":true}"#
    let bom = Data([0xEF, 0xBB, 0xBF])
    #expect(try SafeJSON.checked(Data(text.utf8)) == Data(text.utf8))
    #expect(try SafeJSON.checked(bom + Data(text.utf8)) == Data(text.utf8))
    #expect(try SafeJSON.decode(AssistantLibrary.ShortcutSettings.self, from: bom + Data(text.utf8)).getTranscriptsWithoutAsking)
    // A second mark, damage behind a UTF-8 mark, invalid UTF-8 and a NUL byte are refused.
    var refused: [Data] = [bom + bom + Data(text.utf8), bom + Data(damaged(text, with: #"{"k\q":0,"#).utf8)]
    for bytes: [UInt8] in [[0xC3, 0x28], [0xFF], [0xED, 0xA0, 0x80], [0xC0, 0xAF], [0xF4, 0x90, 0x80, 0x80], [0x00], [0xE2, 0x82]] {
        refused.append(Data(#"{"schema":1,"k":""#.utf8) + Data(bytes) + Data(#""}"#.utf8))
        refused.append(Data(#"{"schema":1,""#.utf8) + Data(bytes) + Data(#"":0}"#.utf8))
    }
    // A NUL byte outside any string, where the control-character check does not look.
    refused.append(Data(#"{"schema":1,"#.utf8) + Data([0x00]) + Data(#""k":0}"#.utf8))
    refused.append(Data([0x00]) + Data(text.utf8))
    for data in refused {
        #expect(SafeJSON.problem(data) != nil, "\([UInt8](data))")
    }
}

@Test func aMarksFileInAnotherEncodingIsRefusedAndEverythingIsPrivate() async throws {
    let (library, support) = library()
    defer { try? FileManager.default.removeItem(at: support) }
    try library.setPrivate(true, range: try #require(RecordingRange(recordingID: "dev:1:e1:40:0")))
    let url = library.directory.appending(path: AssistantLibrary.privateMarksName)
    let good = try String(decoding: Data(contentsOf: url), as: UTF8.self)
    let marks = try library.loadPrivateMarks()
    try (Data([0xEF, 0xBB, 0xBF]) + Data(good.utf8)).write(to: url)
    #expect(try library.loadPrivateMarks() == marks)
    let ids: Set<String> = ["dev:1:e1:10:0", "dev:2:e1:3:0"]
    let files = [good, damaged(good, with: #"{"k\q":0,"#)].flatMap { otherEncodings($0).map(\.1) }
        + damage.map { Data(damaged(good, with: $0).utf8) }
    for data in files {
        try data.write(to: url)
        #expect(throws: AssistantLibraryError.self) { try library.loadPrivateMarks() }
        let stored = StoredPrivacyMarks(library: library, transcripts: FixedTranscriptSources([:]), archive: ArchivePageIndex())
        #expect(await stored.privateRecordings(among: ids) == ids)
    }
}

@Test func theShortcutsSettingsAndAINotesRefuseAnotherEncoding() throws {
    let (library, support) = library()
    defer { try? FileManager.default.removeItem(at: support) }
    try library.setShortcutsGetTranscriptsWithoutAsking(true)
    try library.addAINote(AINote(day: "2026-12-01", title: "T", text: "Text", source: "Shortcuts",
                                 created: Date(timeIntervalSince1970: 1_796_126_400)))
    for name in [AssistantLibrary.shortcutSettingsName, AssistantLibrary.aiNotesName] {
        let url = library.directory.appending(path: name)
        let good = try String(decoding: Data(contentsOf: url), as: UTF8.self)
        for data in otherEncodings(good).map(\.1) + damage.map({ Data(damaged(good, with: $0).utf8) }) {
            try data.write(to: url)
            if name == AssistantLibrary.shortcutSettingsName {
                #expect(throws: AssistantLibraryError.self) { try library.loadShortcutSettings() }
                #expect(!library.shortcutsMayGetTranscriptsWithoutAsking)
            } else {
                #expect(throws: AssistantLibraryError.self) { try library.loadAINotes() }
            }
        }
        try Data(good.utf8).write(to: url)
    }
    #expect(try library.loadShortcutSettings().getTranscriptsWithoutAsking)
    #expect(try library.loadAINotes().map(\.text) == ["Text"])
}

@Test func aDamagedUsageLedgerPausesPaidModelsWithoutACrash() async throws {
    let fresh = InMemoryUsageStorage()
    _ = UsageLedger(storage: fresh)
    let saved = try #require(try fresh.load(UsageLedger.fileName))
    let good = String(decoding: saved, as: UTF8.self)
    let files = otherEncodings(good).map(\.1) + damage.map { Data(damaged(good, with: $0).utf8) }
        + [Data(#"{"schema":1,"settled":{"2026-12":{"p\q":1}},"open":[]}"#.utf8)]
    for data in files {
        let storage = InMemoryUsageStorage()
        try storage.save(data, name: UsageLedger.fileName)
        let ledger = UsageLedger(storage: storage)
        #expect(await ledger.loadProblem != nil)
        await #expect(throws: ModelError.overBudget) {
            _ = try await ledger.reserve(provider: "p", locality: .cloud, price: price, budget: nil, overridden: false,
                                         inputTokens: 1, maxOutputTokens: 1)
        }
        // The damaged file is left as it was.
        #expect(try storage.load(UsageLedger.fileName) == data)
    }
    // The ledger's own file, with or without a UTF-8 mark, still reads.
    for data in [Data(good.utf8), Data([0xEF, 0xBB, 0xBF]) + Data(good.utf8)] {
        let storage = InMemoryUsageStorage()
        try storage.save(data, name: UsageLedger.fileName)
        #expect(await UsageLedger(storage: storage).loadProblem == nil)
    }
}

@Test func aDamagedActivityLogStartsEmptyWithoutACrash() async throws {
    let good = #"{"schema":1,"entries":[],"months":{"2026-12":{"requests":3,"costUSD":0.5}}}"#
    let december = Date(timeIntervalSince1970: 1_796_126_400)   // 2026-12-01
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let storage = InMemoryUsageStorage()
    try storage.save(Data(good.utf8), name: ActivityLog.fileName)
    #expect(await ActivityLog(storage: storage, calendar: calendar).summary(monthOf: december).requests == 3)
    let files = otherEncodings(good).map(\.1) + damage.map { Data(damaged(good, with: $0).utf8) }
        + [Data(#"{"schema":1,"entries":[],"months":{"2026-12\q":{"requests":3,"costUSD":0.5}}}"#.utf8)]
    for data in files {
        let storage = InMemoryUsageStorage()
        try storage.save(data, name: ActivityLog.fileName)
        let log = ActivityLog(storage: storage, calendar: calendar)
        #expect(await log.entries().isEmpty)
        #expect(await log.summary(monthOf: december).requests == 0)
    }
}
