import Foundation

/// The action items of the extractive engine that writes the daily notes' "Action items" (`ExtractiveDailyNotes`),
/// public so the to-dos (phase 4a-1) pull theirs by exactly the same rule when no model can: a sentence is an
/// action item when its words hold one of the cues below. Pure.
public enum ExtractiveActionItems {
    /// The cues, each between spaces so only whole words match.
    static let cues = [" will ", " need to ", " follow up ", " action item ", " todo ", " must "]

    /// The sentences of `text` the engine counts as action items, in order: split at sentence ends and new lines,
    /// runs of white space made single spaces, as the daily notes split a passage.
    public static func sentences(in text: String) -> [String] {
        text.split { ".!?。！？\n".contains($0) }.compactMap { part in
            let sentence = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return !sentence.isEmpty && isAction(words: tokens(sentence)) ? sentence : nil
        }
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
