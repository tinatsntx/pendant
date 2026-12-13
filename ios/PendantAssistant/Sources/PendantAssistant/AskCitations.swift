import Foundation
import PendantModels

/// Checks the citations in a model's answer (design §2.3). The model is asked to cite each statement as
/// `[number "a few exact words from that passage"]`. A citation is kept only when its number is one Keeper
/// sent and its quote is found in that passage's text, compared without case, accents, punctuation or
/// extra spaces. Kept citations show as "[n]"; every other marker is removed from the text. Pure.
public enum AskCitations {
    /// The longest quote read inside a marker.
    public static let maximumQuote = 400

    /// One `[n "quote"]` or `[n]` marker found in an answer.
    struct Marker: Equatable {
        var range: Range<String.Index>
        var number: Int
        /// Nil for a bare `[n]`, which cannot be checked and is dropped.
        var quote: String?
    }

    public struct Checked: Sendable, Equatable {
        /// The answer as shown: checked citations as "[n]", every other marker removed.
        public var text: String
        /// Checked citations in order, each number and quote once.
        public var citations: [AskCitation]
        /// Markers dropped: a number Keeper never sent, a bare number, or a quote not in its passage.
        public var dropped: Int
    }

    /// Checks `answer` against the passages it was sent, keyed by their number.
    public static func check(_ answer: String, passages: [Int: RetrievedPassage]) -> Checked {
        check(answer, numbered: passages.mapValues(AskPassage.recording))
    }

    /// Checks `answer` against the recording passages and imported Limitless history segments it was sent (phase
    /// 6a-4), keyed by their number. An imported segment is checked exactly as a passage is, and its citation names
    /// its entry, segment and hash (`AskCitation.historyLink`), never a recording.
    public static func check(_ answer: String, numbered passages: [Int: AskPassage]) -> Checked {
        var text = ""
        var citations: [AskCitation] = []
        var dropped = 0
        var cursor = answer.startIndex
        for marker in markers(in: answer) {
            var before = String(answer[cursor..<marker.range.lowerBound])
            cursor = marker.range.upperBound
            guard let passage = passages[marker.number], let quote = marker.quote, hasContentWord(quote, in: passage.text),
                  contains(passage.text, quote: quote) else {
                dropped += 1
                // A removed marker takes the space before it, so "said [9 "x"]." reads "said.".
                let next = answer[cursor...].first
                if before.hasSuffix(" "), next == nil || next == " " || next.map({ $0.isPunctuation }) == true {
                    before.removeLast()
                }
                text += before
                continue
            }
            text += before + "[\(marker.number)]"
            let citation = passage.citation(number: marker.number, quote: quote)
            if !citations.contains(where: { $0.number == citation.number && $0.quote == citation.quote }) {
                citations.append(citation)
            }
        }
        text += answer[cursor...]
        return Checked(text: text, citations: citations, dropped: dropped)
    }

    /// Whether a quote holds a word worth grounding on: one that retrieval would search for, not a stop word
    /// of the passage's language and two or more characters unless a number. "the" or "is the" grounds
    /// nothing (review round 1 of PR #58, B6).
    public static func hasContentWord(_ quote: String, in passage: String) -> Bool {
        let stop = QueryTerms.stopWords(for: QueryTerms.language(of: passage))
        return QueryTerms.words(quote).contains { !stop.contains($0) && ($0.count > 1 || $0.allSatisfy(\.isNumber)) }
    }

    /// Whether `quote`'s words appear, in order and next to each other, among `passage`'s words, both folded
    /// as the passage index folds them (`QueryTerms.words`: no case, no accents, letters and digits only).
    public static func contains(_ passage: String, quote: String) -> Bool {
        let wanted = QueryTerms.words(quote)
        let words = QueryTerms.words(passage)
        guard !wanted.isEmpty, wanted.count <= words.count else { return false }
        for start in 0...(words.count - wanted.count) where words[start] == wanted[0] {
            if Array(words[start..<(start + wanted.count)]) == wanted { return true }
        }
        return false
    }

    private static let openingQuotes: Set<Character> = ["\"", "\u{201C}", "\u{201D}", "\u{201E}"]
    private static let closingQuotes: Set<Character> = ["\"", "\u{201C}", "\u{201D}"]

    /// Every well-formed marker, in order. Anything else in brackets is left as text.
    static func markers(in text: String) -> [Marker] {
        var found: [Marker] = []
        var index = text.startIndex
        while let open = text[index...].firstIndex(of: "[") {
            if let marker = marker(in: text, at: open) {
                found.append(marker)
                index = marker.range.upperBound
            } else {
                index = text.index(after: open)
            }
        }
        return found
    }

    /// The marker starting at `open`, which holds "[": a number of one to three digits, then "]" or a
    /// separator (spaces, ":" or ",") and a quote in double quotes, then "]".
    private static func marker(in text: String, at open: String.Index) -> Marker? {
        var index = text.index(after: open)
        func skipSpaces() {
            while index < text.endIndex, text[index] == " " { index = text.index(after: index) }
        }
        skipSpaces()
        var digits = ""
        while index < text.endIndex, let digit = text[index].wholeNumberValue, text[index].isASCII, digits.count < 3 {
            digits.append(String(digit))
            index = text.index(after: index)
        }
        guard let number = Int(digits), number > 0, index < text.endIndex else { return nil }
        skipSpaces()
        if index < text.endIndex, text[index] == ":" || text[index] == "," {
            index = text.index(after: index)
            skipSpaces()
        }
        guard index < text.endIndex else { return nil }
        if text[index] == "]" {
            return Marker(range: open..<text.index(after: index), number: number, quote: nil)
        }
        guard openingQuotes.contains(text[index]) else { return nil }
        index = text.index(after: index)
        let quoteStart = index
        var length = 0
        while index < text.endIndex, !closingQuotes.contains(text[index]), text[index] != "]", !text[index].isNewline {
            index = text.index(after: index)
            length += 1
            guard length <= maximumQuote else { return nil }
        }
        guard index < text.endIndex, closingQuotes.contains(text[index]) else { return nil }
        let quote = String(text[quoteStart..<index])
        index = text.index(after: index)
        skipSpaces()
        guard index < text.endIndex, text[index] == "]" else { return nil }
        return Marker(range: open..<text.index(after: index), number: number, quote: quote)
    }
}
