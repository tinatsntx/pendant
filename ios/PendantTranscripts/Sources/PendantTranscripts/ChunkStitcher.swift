import Foundation

struct ChunkStitcher {
    private(set) var segments: [TranscriptSegment] = []

    /// Legacy recognition returns chunk-relative word segments. Match the overlapping suffix
    /// against the new prefix using both text and time so repeated words can remain distinct.
    mutating func append(_ local: [TranscriptSegment], at offset: TimeInterval, overlap: TimeInterval) {
        let incoming = local.map {
            TranscriptSegment(
                startOffset: $0.startOffset + offset,
                endOffset: $0.endOffset + offset,
                text: $0.text,
                confidence: $0.confidence
            )
        }
        let tolerance = 0.5
        let previousOverlap = Array(segments.reversed().prefix { $0.endOffset >= offset - tolerance }.reversed())
        let newOverlap = incoming.prefix { $0.startOffset < offset + overlap + tolerance }
        let maximum = min(previousOverlap.count, newOverlap.count)
        var duplicates = maximum
        while duplicates > 0 {
            let pairs = zip(previousOverlap.suffix(duplicates), newOverlap.prefix(duplicates))
            if pairs.allSatisfy({ old, new in
                comparable(old.text) == comparable(new.text)
                    && (abs(old.startOffset - new.startOffset) <= tolerance
                        || max(old.startOffset, new.startOffset) < min(old.endOffset, new.endOffset))
            }) {
                break
            }
            duplicates -= 1
        }
        segments.append(contentsOf: incoming.dropFirst(duplicates))
    }

    private func comparable(_ text: String) -> String {
        text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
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
