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

    /// Reject dangling auxiliaries, predictions and missing objects, including when the model rewrites them.
    public static func hasActionDetail(_ text: String) -> Bool {
        let line = words(text)
        if likelyPlayback(text) { return false }
        if ["will", "must", "need to", "have to", "going to", "i ll", "we ll", "should", "agreed to",
            "promise to", "need to talk", "need to do", "need to find", "must be", "need to be"]
            .contains(where: { line.hasSuffix(" " + $0 + " ") }) { return false }
        return !["must be mistaken", "must have been", "must be dreaming", "find where we belong",
                 "find who we are", "will always be", "will never be", "it will be", "there will be"]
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
                    if tail.count >= 2, !["never", "not", "see", "be", "know", "feel", "probably"].contains(tail[0]) {
                        return true
                    }
                }
            }
            return false
        }
    }
}
