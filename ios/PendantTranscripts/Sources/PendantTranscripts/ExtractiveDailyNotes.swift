import Foundation

enum ExtractiveDailyNotes {
    private static let stopWords = Set("""
        a an and are as at be been but by can did do for from had has have he her here him his how i if in into is it
        its me my of on or our she so than that the their them then there these they this those to up us was we were
        will with would you your
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    static func summarize(_ passages: [String]) throws -> String {
        var sentences: [String] = []
        var frequencies: [String: Int] = [:]
        var decisions: [String] = []
        var actions: [String] = []
        var people: [String] = []
        let namePattern = try NSRegularExpression(pattern:
            #"\b(?:[Ww]ith|[Aa]sk|[Tt]ell|[Tt]hank|[Cc]ontact|[Nn]amed)\s+(\p{Lu}[\p{L}'’-]+)|\b(\p{Lu}[\p{L}'’-]+)\s+(?:said|asked|agreed|will)\b"#)
        for passage in passages {
            try Task.checkCancellation()
            let parts = passage.split { ".!?。！？\n".contains($0) }
            for part in parts {
                try Task.checkCancellation()
                let sentence = part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !sentence.isEmpty else { continue }
                sentences.append(sentence)
                let words = tokens(sentence)
                for word in words where word.count <= 40 && !stopWords.contains(word) {
                    frequencies[word, default: 0] += 1
                }
                let padded = " " + words.joined(separator: " ") + " "
                if [" decided ", " agreed ", " approved ", " chose ", " decision "].contains(where: padded.contains) {
                    append(sentence, to: &decisions)
                }
                // The same rule the to-dos pull their extractive action items by.
                if ExtractiveActionItems.isAction(words: words) {
                    append(sentence, to: &actions)
                }
                if people.count < 5 {
                    namePattern.enumerateMatches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)) { match, _, _ in
                        guard let match else { return }
                        for index in 1..<match.numberOfRanges {
                            if let range = Range(match.range(at: index), in: sentence) {
                                let name = String(sentence[range])
                                if !stopWords.contains(name.lowercased()) { append(name, to: &people, limit: 5) }
                            }
                        }
                    }
                }
            }
        }

        let keywords = frequencies.keys.sorted { lhs, rhs in
            let l = frequencies[lhs, default: 0], r = frequencies[rhs, default: 0]
            return l == r ? lhs < rhs : l > r
        }.prefix(5)
        let important = Set(keywords)
        var representative: String?
        var bestScore = -1
        for sentence in sentences {
            try Task.checkCancellation()
            let score = Set(tokens(sentence)).intersection(important).count
            if score > bestScore {
                representative = sentence
                bestScore = score
            }
        }
        let topics = [keywords.joined(separator: ", "), representative.map { excerpt($0) } ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " — ")
        return [
            "Key topics: " + (topics.isEmpty ? excerpt(passages.first ?? "") : topics),
            "Decisions: " + listed(decisions),
            "Action items: " + listed(actions),
            "People mentioned: " + listed(people)
        ].joined(separator: "\n\n")
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func excerpt(_ text: String) -> String {
        let prefix = text.prefix(160)
        return String(prefix) + (prefix.endIndex < text.endIndex ? "…" : "")
    }

    private static func append(_ text: String, to list: inout [String], limit: Int = 2) {
        guard list.count < limit else { return }
        let short = excerpt(text)
        if !list.contains(short) { list.append(short) }
    }

    private static func listed(_ values: [String]) -> String {
        values.isEmpty ? "None identified." : values.joined(separator: " · ")
    }
}
