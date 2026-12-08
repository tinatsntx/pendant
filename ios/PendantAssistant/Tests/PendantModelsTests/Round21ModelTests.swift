import Foundation
@testable import PendantModels
import Testing

// Review of PR #28 at 8409fc4 (Gemini): an AI note's day is checked on read as on write
// (`PrivateMarkSet.isDay`): `yyyy-MM-dd`, a real calendar date, nothing more. Like the Private marks,
// a file holding any other day is refused whole and never rewritten, so no bogus day becomes a Today
// row. Synthetic data only.

/// Days as they would appear between the quotes in the file. Each is refused.
private let badDays: [String] = [
    "not-a-date", "../../other", "2026-12-01 ", " 2026-12-01", "2026-02-30", "2026-13-01", "2026-00-10", "2026-12-32",
    "", "2026-1-01", "2026-12-1", "26-12-01", "2026/12/01", "2026-12-01T00:00", "+2026-12-01", #"2026-12-01\n"#,
    "２０２６-12-01", "2026-12-01-01",
]

@Test func everyBadAINoteDayRefusesTheWholeFile() throws {
    let support = FileManager.default.temporaryDirectory.appending(path: "round21-\(UUID().uuidString)", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: support) }
    let library = AssistantLibrary(support: support, privacyEpoch: PrivacyEpoch())
    let created = Date(timeIntervalSince1970: 1_796_126_400)
    try library.addAINote(AINote(day: "2026-12-01", title: nil, text: "First", source: "Shortcuts", created: created))
    try library.addAINote(AINote(day: "2024-02-29", title: nil, text: "Leap day", source: "Shortcuts", created: created))
    #expect(try library.loadAINotes().map(\.day) == ["2026-12-01", "2024-02-29"])
    let url = library.directory.appending(path: AssistantLibrary.aiNotesName)
    let good = try String(decoding: Data(contentsOf: url), as: UTF8.self)
    try #require(good.contains(#""day":"2026-12-01""#))
    for day in badDays {
        let text = good.replacingOccurrences(of: #""day":"2026-12-01""#, with: #""day":""# + day + #"""#)
        try #require(text != good)
        try Data(text.utf8).write(to: url)
        #expect(throws: AssistantLibraryError.self, "\(day)") { try library.loadAINotes() }
        // Never rewritten: adding a note is refused and the file stays as it was.
        #expect(throws: AssistantLibraryError.self) {
            try library.addAINote(AINote(day: "2026-12-02", title: nil, text: "More", source: "Shortcuts", created: created))
        }
        #expect(try Data(contentsOf: url) == Data(text.utf8))
    }
    try Data(good.utf8).write(to: url)
    #expect(try library.loadAINotes().count == 2)
}
