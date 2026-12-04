import Foundation

/// Text the owner brought back from another AI app, saved with the "Save AI result to Keeper"
/// Shortcuts action (phase 2b). It lives in `Assistant Library/ai-notes.json`, which is backed up
/// with the rest of the folder, and appears on its day in Today as an "AI note" with its source label.
///
/// An AI note was written outside Keeper from text Keeper cannot trace, so its sources are unknown
/// and it counts as Private (§4.3): it is never included in a hand-off or sent to a provider.
public struct AINote: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    /// `yyyy-MM-dd` in the iPhone's time zone.
    public var day: String
    public var title: String?
    public var text: String
    /// Where the owner says it came from, such as "ChatGPT". Shown as given; never a link.
    public var source: String
    public var created: Date

    public init(id: String = UUID().uuidString, day: String, title: String?, text: String, source: String, created: Date) {
        self.id = id
        self.day = day
        self.title = title
        self.text = text
        self.source = source
        self.created = created
    }

    /// "AI note · from ChatGPT".
    public var sourceLabel: String { "AI note · from \(source)" }
}

public struct AINoteFile: Codable, Sendable, Equatable {
    public static let schema = 1
    public var schema: Int
    public var notes: [AINote]

    public init(notes: [AINote] = []) {
        schema = Self.schema
        self.notes = notes
    }
}

/// The rules for a new AI note, apart from storage, so they can be tested alone.
public enum AINoteRules {
    /// Longest text kept. Longer text is cut with a note saying so.
    public static let maximumTextCharacters = 20_000
    public static let maximumTitleCharacters = 200
    public static let maximumSourceCharacters = 60
    public static let defaultSource = "Shortcuts"

    /// A note ready to save, or why the text cannot be saved.
    public static func make(text: String, title: String?, source: String?, day: String, now: Date,
                            id: String = UUID().uuidString) throws -> (note: AINote, truncated: Bool) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw AssistantLibraryError("There is no text to save.") }
        guard PrivateMarkSet.isDay(day) else { throw AssistantLibraryError("The date could not be read.") }
        var kept = body
        var truncated = false
        if body.count > maximumTextCharacters {
            kept = String(body.prefix(maximumTextCharacters))
                + "\n\n[Keeper kept the first \(maximumTextCharacters) of \(body.count) characters.]"
            truncated = true
        }
        func line(_ value: String?, limit: Int) -> String? {
            let flat = (value ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return flat.isEmpty ? nil : String(flat.prefix(limit))
        }
        let note = AINote(id: id, day: day, title: line(title, limit: maximumTitleCharacters), text: kept,
                          source: line(source, limit: maximumSourceCharacters) ?? defaultSource, created: now)
        return (note, truncated)
    }

    /// Days with notes matching every word of `query`, case- and diacritic-insensitively, newest first.
    public static func days(matching query: String, in notes: [AINote]) -> [String] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let matches = notes.filter { note in
            let haystack = [note.title ?? "", note.text, note.source].joined(separator: "\n")
            return words.allSatisfy { haystack.range(of: $0, options: options) != nil }
        }
        return Array(Set(matches.map(\.day))).sorted(by: >)
    }
}
