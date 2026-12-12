import Foundation

/// The action items of the extractive engine that writes the daily notes' "Action items" (`ExtractiveDailyNotes`),
/// public so the to-dos (phase 4a-1) judge theirs by exactly the same cues when no model can: a sentence is an
/// action item when its words hold one of the cues below. The to-dos split a passage into sentences by their own
/// abbreviation-aware rule (`TodoExtraction.sentences`, Codex review of PR #62); the daily notes split theirs as
/// they always have. Pure.
public enum ExtractiveActionItems {
    /// The cues, each between spaces so only whole words match.
    static let cues = [" will ", " need to ", " follow up ", " action item ", " todo ", " must "]

    /// Whether `sentence` is an action item: its words hold one of the cues.
    public static func isAction(_ sentence: String) -> Bool {
        isAction(words: tokens(sentence))
    }

    /// Whether a sentence's lowercased words hold an action cue.
    static func isAction(words: [String]) -> Bool {
        let padded = " " + words.joined(separator: " ") + " "
        return cues.contains(where: padded.contains)
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
