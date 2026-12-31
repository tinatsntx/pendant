import Foundation

/// Conservative English cues for automatic surfaces. Never edits the transcript or hides ordinary search hits.
public enum MeetingSignal {
    private static func words(_ line: String) -> String {
        " " + QueryTerms.words(line).joined(separator: " ") + " "
    }

    private static let background = [
        "doors will open", "doors open on the", "stand clear of the", "mind the gap", "next station is",
        "previously on", "on the next episode", "next time on", "skip intro", "end credits",
        "a netflix original", "subtitles by", "closed captioning", "like and subscribe", "after these messages",
        "this program contains", "viewer discretion is advised", "this program is brought to you by",
        "this episode is sponsored by", "this portion of our broadcast", "stay tuned for scenes",
        "back after this commercial break",
        "don t forget to subscribe", "hit the notification bell", "a message from our sponsors",
        "and now back to our regularly scheduled", "coverage continues after the break",
        "live from the newsroom", "welcome back to the show", "you re watching live coverage",
        "call now to order", "for a limited time only", "individual results may vary"
    ]

    public static func likelyPlayback(_ text: String) -> Bool {
        hasBackgroundCue(words(text))
    }

    private static func hasBackgroundCue(_ line: String) -> Bool {
        background.contains { line.contains(" " + $0 + " ") }
    }

    /// These phrases are ambiguous on their own. Only use them together with
    /// independent acoustic evidence from the same few seconds of audio.
    public static func needsPlaybackEvidence(_ text: String) -> Bool {
        let line = words(text)
        // A sign-off can be followed by an ordinary object or plan, as in
        // “watching the kids” or “right back after lunch”.
        let cue = line.hasSuffix(" thanks for watching ") || line.hasSuffix(" we ll be right back ") ||
            ["stay tuned", "coming up next", "welcome back",
                "thanks for joining us", "back to you", "back to the studio", "commercial break",
                "after the break", "at halftime", "from the field", "live coverage",
                "the final score", "in tonight s news", "breaking news", "our next guest",
                "our studio audience", "the crowd goes wild", "this season", "our sponsor",
                "visit our website", "offer ends", "terms and conditions apply", "streaming now"]
            .contains { line.contains(" " + $0 + " ") }
        return cue && !personalSpeech(text, line: line)
    }

    private static func personalSpeech(_ text: String, line: String) -> Bool {
        [" remind me ", " can you ", " could you ", " did you ", " i promised ", " i need to ",
         " i ll call ", " i will send ", " we agreed ", " turn off the tv ", " turn the tv "]
            .contains(where: line.contains) || commitment(text, line: line)
    }

    /// Count independent classification windows, not the number of labels
    /// returned for one window. A song, crowd or laugh alone isn't a TV.
    public struct SoundEvidence: Sendable {
        private var media = Set<Int>()
        private var production = Set<Int>()

        public init() {}
        public mutating func observe(_ label: String, confidence: Double, second: Int) {
            guard (0...1).contains(confidence), second >= 0 else { return }
            switch label {
            case "television", "tv", "radio", "television_sound":
                if confidence >= 0.85 { media.insert(second) }
            case "music", "applause", "cheering", "crowd", "clapping":
                if confidence >= 0.72 { production.insert(second) }
            default: break
            }
        }

        public func supportsPlayback(_ text: String) -> Bool {
            if media.count >= 2 { return !MeetingSignal.isPersonalReply(text) }
            return production.count >= 2 && MeetingSignal.needsPlaybackEvidence(text)
        }
    }

    /// Keep a mixed conversation on the main timeline. A line from a
    /// broadcast is never enough to bury a personal reply beside it.
    public static func foldPlayback(_ signals: [Bool], modelSuggestsPlayback: Bool,
                                    includesPersonalReply: Bool) -> Bool {
        guard !signals.isEmpty, !includesPersonalReply else { return false }
        if modelSuggestsPlayback { return true }
        let count = signals.count(where: { $0 })
        return count == signals.count || (count >= 2 && count * 3 >= signals.count * 2)
    }

    public static func isPersonalReply(_ text: String) -> Bool {
        personalSpeech(text, line: words(text))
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
        guard hasActionDetail(label), !quotes.contains(where: { negated(words($0)) || likelyPlayback($0) }) else { return false }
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

    /// A presenter promising the next segment is not making a personal
    /// commitment. Check the sentence, so a separate reply can still count.
    private static func hostAnnouncement(_ line: String) -> Bool {
        guard line.contains(" we ll ") || line.contains(" we will "), !line.contains(" i ") else { return false }
        let handoff = line.contains(" coming up next ") || line.contains(" stay tuned ")
        guard handoff || line.contains(" after the break ") else { return false }
        // Require a handoff and presenter language in the same sentence.
        // A guest, a break or a forecast can also belong to a work meeting.
        if line.contains(" our next guest ") {
            return ["talk to", "talk with", "speak to", "welcome", "introduce", "meet", "be joined by"].contains { verb in
                line.contains(" we ll " + verb + " ") || line.contains(" we will " + verb + " ")
            }
        }
        guard [" we ll show you ", " we will show you ", " we ll bring you ", " we will bring you "]
            .contains(where: line.contains) else { return false }
        let topics = [" the highlights ", " the forecast ", " the headlines ", " our coverage ", " more on this story "]
        if handoff {
            return topics.contains(where: line.contains) || line.contains(" the latest updates ")
        }
        // “After the break” alone is weak evidence. “The forecast model”
        // and “the highlights of our proposal” are ordinary work topics.
        return topics.contains { line.hasSuffix($0) || line.hasSuffix($0 + "after the break ") }
    }

    /// Reject dangling auxiliaries, predictions and missing objects, including when the model rewrites them.
    public static func hasActionDetail(_ text: String) -> Bool {
        let line = words(text)
        if negated(line) || hasBackgroundCue(line) || hostAnnouncement(line) { return false }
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
    public static func commitment(_ text: String) -> Bool {
        commitment(text, line: words(text))
    }

    private static func commitment(_ text: String, line: String) -> Bool {
        guard line.contains(" i ") || line.contains(" we "), !hasBackgroundCue(line) else { return false }
        return TodoExtraction.sentences(in: text).contains { sentence in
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
