import Foundation

/// Conservative English cues for automatic surfaces. Never edits the transcript or hides ordinary search hits.
public enum MeetingSignal {
    private static func words(_ line: String) -> String {
        " " + QueryTerms.words(line).joined(separator: " ") + " "
    }

    private static let background = [
        "doors will open", "doors open on the", "stand clear of the", "mind the gap", "next station is",
        "previously on", "on the next episode", "next time on", "skip intro", "end credits",
        "a netflix original", "subtitles by", "closed captioning", "like and subscribe", "after these messages"
    ]

    public static func likelyPlayback(_ text: String) -> Bool {
        let line = words(text)
        return background.contains { line.contains(" " + $0 + " ") }
    }

    // QueryTerms splits contractions at either kind of apostrophe. Check the source too:
    // a model may quote just the verb and object of a declined task.
    private static func negated(_ line: String) -> Bool {
        let normalized = line.replacingOccurrences(of: " don t forget to ", with: " remember to ")
            .replacingOccurrences(of: " do not forget to ", with: " remember to ")
        return [" no need to ", " no longer need to ", " don t ", " dont ", " do not ",
                " doesn t need to ", " didn t need to ", " not required to ", " not going to ",
                " won t ", " will not ", " ll not ", " should not ", " shouldn t ", " must not "]
            .contains(where: normalized.contains)
    }

    // Short commands can be reworded summaries of real requests, or snippets of narration.
    // For an ambiguous fragment, require evidence of intent in the recorded words.
    static func supportedSuggestion(_ label: String, quotes: [String]) -> Bool {
        guard hasActionDetail(label), !quotes.contains(where: { negated(words($0)) }) else { return false }
        let line = words(label)
        let parts = line.split(separator: " ")
        // The clause splitter leaves the join on the first action of a compound sentence.
        // Only reject it when it's actually the end of the proposed reminder.
        if let last = parts.last, ["and", "or", "but", "with", "because"].contains(last) { return false }
        if line.hasPrefix(" need to ") && !TodoExtraction.isClauseVerb(String(parts.dropFirst(2).first ?? "")) {
            return false
        }
        guard (line.hasPrefix(" check the ") && parts.count == 3) || line.hasPrefix(" see ") else { return true }
        return quotes.contains { quote in
            let source = words(quote)
            return [" please ", " will ", " ll ", " must ", " need to ", " have to ", " remember to ",
                    " remind me ", " can you ", " could you ", " would you ", " action item ", " todo ",
                    " tomorrow ", " today ", " tonight ", " by ", " before "]
                .contains(where: source.contains)
        }
    }

    /// Reject dangling auxiliaries, predictions and missing objects, including when the model rewrites them.
    public static func hasActionDetail(_ text: String) -> Bool {
        let line = words(text)
        if negated(line) || background.contains(where: { line.contains(" " + $0 + " ") }) { return false }
        // Explanations of needs, predictions and stumbles are commonly misread as assignments.
        if [" need to be able to ", " need to know is ", " must be some ", " need to like "]
            .contains(where: line.contains) { return false }
        if let vague = line.range(of: " need to find some "),
           line[vague.upperBound...].split(separator: " ").count <= 1 { return false }
        if ["need to get done", "need to have done", "need to be done", "remind you", "remind me",
            "all of you", "see what s there", "see what is there", "a large quantity", "a small quantity"]
            .contains(where: { line.hasSuffix(" " + $0 + " ") }) { return false }
        if [" will ", " must ", " need to ", " i ll ", " we ll "].contains(where: line.contains) {
            let parts = line.split(separator: " ")
            // A cut-off object or an abstract identity question is not enough to act on.
            if let last = parts.last, ["a", "the", "an", "my", "your", "our", "their", "to", "for", "that"].contains(last) {
                return false
            }
            if [" who we ", " where we ", " who i ", " where i "].contains(where: line.contains),
               [" are ", " belong ", " am "].contains(where: line.hasSuffix) { return false }
            if let will = parts.firstIndex(of: "will"), will > 0,
               ["weather", "storm", "train", "flight", "doors", "door", "rain", "it", "there", "this", "that"]
                .contains(parts[will - 1]) { return false }
        }
        if ["will", "must", "need to", "have to", "going to", "i ll", "we ll", "should", "agreed to",
            "promise to", "need to talk", "need to do", "need to find", "must be", "need to be"]
            .contains(where: { line.hasSuffix(" " + $0 + " ") }) { return false }
        return !["must be mistaken", "must have been", "must be dreaming", "must be lying", "must be wrong",
                 "will always be", "will never", "ll never", "will always love", "will probably"]
            .contains { line.contains(" " + $0 + " ") }
    }

    static func asksForCommitments(_ question: String) -> Bool {
        let q = words(question)
        return ["what did i agree to", "what have i agreed to", "what did i promise", "what have i promised",
                "what did i commit to", "what are my commitments"].contains { q.hasPrefix(" " + $0 + " ") }
    }

    /// 'Will' alone is a very common search hit. Require a speaker plus an actual undertaking.
    static func commitment(_ text: String) -> Bool {
        TodoExtraction.sentences(in: text).contains { sentence in
            guard hasActionDetail(sentence) else { return false }
            let line = words(sentence)
            for subject in ["i", "we"] {
                for cue in ["will", "ll", "agreed to", "agree to", "promised to", "promise to", "committed to", "commit to"] {
                    guard let match = line.range(of: " " + subject + " " + cue + " ") else { continue }
                    let tail = line[match.upperBound...].split(separator: " ")
                    if tail.count >= 2, !["never", "not", "see", "know", "feel", "probably"].contains(tail[0]),
                       tail[0] != "be" || (tail.count >= 3 && tail[1].hasSuffix("ing")) {
                        return true
                    }
                }
            }
            return false
        }
    }
}
