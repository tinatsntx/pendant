import Foundation

struct ChunkStitcher {
    private(set) var segments: [TranscriptSegment] = []

    /// Keep one prefix from the earlier window and one suffix from the later window.
    mutating func append(_ local: [TranscriptSegment], at offset: TimeInterval, overlap: TimeInterval) {
        let incoming = local.map {
            TranscriptSegment(
                startOffset: $0.startOffset + offset,
                endOffset: $0.endOffset + offset,
                text: $0.text,
                confidence: $0.confidence
            )
        }
        let end = offset + overlap
        let old = Array(segments.reversed().prefix { $0.endOffset > offset }.reversed())
        let new = Array(incoming.prefix { $0.startOffset < end })
        guard !old.isEmpty, !new.isEmpty else {
            segments.append(contentsOf: incoming)
            return
        }

        let middle = offset + overlap / 2
        let keepOld: Int
        let skipNew: Int
        if let anchor = alignedWord(old, new, near: middle) {
            // In the first half the old window has more leading context. In the second
            // half the new window has more trailing context, including the full last word.
            keepOld = anchor.keepOld
            skipNew = anchor.skipNew
        } else if old.allSatisfy({ $0.endOffset <= new[0].startOffset }) {
            // Both recognitions can end up on the same side of the window
            // midpoint even though they cover distinct audio. Cutting there
            // loses an entire word (including short words such as "not").
            // Try the drift-tolerant alignment first to avoid duplicating it.
            segments.append(contentsOf: incoming)
            return
        } else {
            // Different tokenizations can share no words. Cut in a common pause, keeping
            // a disputed span (e.g. "don't" / "do not") entirely on one side.
            let words = old + new
            let boundaries = [middle, offset, end] + words.flatMap { [$0.startOffset, $0.endOffset] }
            let pause = boundaries.filter { time in
                (offset...end).contains(time)
                    && !words.contains { $0.startOffset < time && time < $0.endOffset }
            }.min { abs($0 - middle) < abs($1 - middle) }
            if let pause {
                keepOld = old.prefix { $0.startOffset < pause }.count
                skipNew = new.prefix { $0.startOffset < pause }.count
            } else {
                // Continuous disagreement through both edges. Keep one complete reading.
                let keepPrevious = old[0].startOffset < offset && new[new.count - 1].endOffset <= end
                keepOld = keepPrevious ? old.count : 0
                skipNew = keepPrevious ? new.count : 0
            }
        }
        segments.removeLast(old.count - keepOld)
        segments.append(contentsOf: incoming.dropFirst(skipNew))
    }

    private struct Anchor {
        let keepOld: Int
        let skipNew: Int
        let time: TimeInterval
    }

    private struct Alignment {
        var matches = 0
        var timingError = 0.0
        var anchor: Anchor?

        func outranks(_ other: Self) -> Bool {
            matches == other.matches ? timingError < other.timingError : matches > other.matches
        }
    }

    /// A time-bounded longest common subsequence. For repeated words, prefer the alignment
    /// with the least timestamp drift. Only its match nearest the middle is needed to splice.
    private func alignedWord(_ old: [TranscriptSegment], _ new: [TranscriptSegment], near middle: Double) -> Anchor? {
        func token(_ word: TranscriptSegment) -> String {
            word.text.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let newTokens = new.map(token)
        var previous = Array(repeating: Alignment(), count: new.count + 1)
        for (i, left) in old.enumerated() {
            var row = previous
            let leftToken = token(left)
            let leftTime = (left.startOffset + left.endOffset) / 2
            for (j, right) in new.enumerated() {
                var best = previous[j + 1]
                if row[j].outranks(best) { best = row[j] }
                let rightTime = (right.startOffset + right.endOffset) / 2
                let drift = abs(leftTime - rightTime)
                if !leftToken.isEmpty, leftToken == newTokens[j], drift <= 0.5 {
                    var match = previous[j]
                    match.matches += 1
                    match.timingError += drift
                    let time = (leftTime + rightTime) / 2
                    let canKeepLeft = j + 1 == new.count || left.startOffset <= new[j + 1].startOffset
                    let canKeepRight = i == 0 || old[i - 1].startOffset <= right.startOffset
                    if canKeepLeft || canKeepRight,
                       abs(time - middle) < (match.anchor.map { abs($0.time - middle) } ?? .infinity) {
                        let keepLeft = canKeepLeft && (time <= middle || !canKeepRight)
                        match.anchor = Anchor(keepOld: i + (keepLeft ? 1 : 0),
                                              skipNew: j + (keepLeft ? 1 : 0), time: time)
                    }
                    if match.outranks(best) { best = match }
                }
                row[j + 1] = best
            }
            previous = row
        }
        return previous[new.count].anchor
    }
}

extension Array where Element == TranscriptSegment {
    /// Combine contiguous timed pieces into short, readable passages, preserving seek precision.
    func passages(separator: String) -> [TranscriptSegment] {
        var passages: [TranscriptSegment] = []
        var group: [TranscriptSegment] = []
        for part in self {
            if let first = group.first, let last = group.last,
               part.startOffset - first.startOffset >= 2 || part.startOffset - last.endOffset > 0.8 {
                passages.append(Self.passage(group, separator: separator))
                group.removeAll(keepingCapacity: true)
            }
            group.append(part)
        }
        if !group.isEmpty {
            passages.append(Self.passage(group, separator: separator))
        }
        return passages.filter { !$0.text.isEmpty }
    }

    private static func passage(_ parts: Self, separator: String) -> TranscriptSegment {
        let confidences = parts.compactMap(\.confidence)
        let confidence = confidences.isEmpty ? nil : confidences.reduce(0, +) / Double(confidences.count)
        return TranscriptSegment(
            startOffset: parts[0].startOffset,
            endOffset: parts.map(\.endOffset).max() ?? parts[0].endOffset,
            text: parts.map(\.text).joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines),
            confidence: confidence
        )
    }
}
