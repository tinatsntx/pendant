import Foundation
@testable import PendantTranscripts
import Testing

@Test func overlappingWindowsKeepDistinctRepeatedWordsAndGlobalOffsets() {
    var stitcher = ChunkStitcher()
    stitcher.append([
        .init(startOffset: 0, endOffset: 0.5, text: "begin"),
        .init(startOffset: 53.3, endOffset: 53.5, text: "Lantern"),
        .init(startOffset: 53.6, endOffset: 53.9, text: "glows.")
    ], at: 0, overlap: 2)
    stitcher.append([
        .init(startOffset: 0.2, endOffset: 0.5, text: "lantern"),
        .init(startOffset: 0.5, endOffset: 0.8, text: "glows"),
        .init(startOffset: 1.3, endOffset: 1.6, text: "glows"),
        .init(startOffset: 2.1, endOffset: 2.4, text: "again")
    ], at: 53, overlap: 2)
    #expect(stitcher.segments.map(\.text) == ["begin", "Lantern", "glows.", "glows", "again"])
    #expect(stitcher.segments[3].startOffset == 54.3)
    #expect(stitcher.segments[4].endOffset == 55.4)
}

@Test func aRepeatedWordBeyondTheOverlapIsRetained() {
    var stitcher = ChunkStitcher()
    stitcher.append([.init(startOffset: 54.8, endOffset: 55, text: "lantern")], at: 0, overlap: 2)
    stitcher.append([.init(startOffset: 2.15, endOffset: 2.3, text: "lantern")], at: 53, overlap: 2)
    #expect(stitcher.segments.count == 2)
}

/// The second window starts at 10s and overlaps the first by 2s.
private func stitch(_ old: [(String, Double, Double)], _ new: [(String, Double, Double)]) -> [String] {
    func words(_ entries: [(String, Double, Double)]) -> [TranscriptSegment] {
        entries.map { TranscriptSegment(startOffset: $0.1, endOffset: $0.2, text: $0.0) }
    }
    var stitcher = ChunkStitcher()
    stitcher.append(words(old), at: 0, overlap: 2)
    stitcher.append(words(new), at: 10, overlap: 2)
    let starts = stitcher.segments.map(\.startOffset)
    #expect(starts == starts.sorted())
    return stitcher.segments.map(\.text)
}

@Test func clippedLastWordUsesTheFullWordFromTheNextWindow() {
    let result = stitch([("the", 10.1, 10.4), ("quick", 10.5, 10.8), ("brown", 11, 11.4), ("jum", 11.8, 12)],
                        [("the", 0, 0.3), ("quick", 0.4, 0.7), ("brown", 1.05, 1.4),
                         ("jumped", 1.8, 2.2), ("over", 2.3, 2.5)])
    #expect(result == ["the", "quick", "brown", "jumped", "over"])
    #expect(stitch([("jum", 11.8, 12)], [("jumped", 1.8, 2.2)]) == ["jumped"])
}

@Test func clippedFirstWordUsesTheFullWordFromThePreviousWindow() {
    let result = stitch([("lantern", 9.7, 10.3), ("glows", 10.4, 10.8)],
                        [("turn", 0, 0.3), ("glows", 0.45, 0.8), ("again", 2.2, 2.5)])
    #expect(result == ["lantern", "glows", "again"])
    #expect(stitch([("lantern", 9.7, 10.3)], [("turn", 0, 0.3)]) == ["lantern"])
}

@Test func contractionIsTakenEntirelyFromOneWindow() {
    let result = stitch([("we", 9, 9.2), ("don't", 10.4, 11.15), ("go", 11.3, 11.5)],
                        [("do", 0.4, 0.7), ("not", 0.75, 1.15), ("go", 1.32, 1.52), ("yet", 2, 2.3)])
    #expect(result == ["we", "don't", "go", "yet"])
    let withoutAnchor = stitch([("don't", 10.4, 11.1)], [("do", 0.4, 0.7), ("not", 0.75, 1.1)])
    #expect(withoutAnchor == ["don't"])
}

@Test func silentOverlapAndOneSidedSpeechKeepTheRecordedWords() {
    #expect(stitch([("before", 8, 9)], [("after", 2.1, 2.4)]) == ["before", "after"])
    #expect(stitch([("heard", 11, 11.3)], []) == ["heard"])
    #expect(stitch([], [("heard", 0.8, 1.1)]) == ["heard"])
}

@Test func identicalOverlapProducesOneCopyOfEachWord() {
    #expect(stitch([("one", 10.2, 10.5), ("two", 11.1, 11.4)],
                   [("one", 0.2, 0.5), ("two", 1.1, 1.4), ("three", 2.2, 2.4)]) == ["one", "two", "three"])
}

@Test func nonoverlappingSpeechOnTheSameSideOfTheCutKeepsBothWords() {
    #expect(stitch([("do", 11.10, 11.30)], [("not", 1.55, 1.80), ("send", 2.2, 2.5)]) == ["do", "not", "send"])
    #expect(stitch([("call", 10.10, 10.25)], [("Alex", 0.55, 0.90)]) == ["call", "Alex"])
    #expect(stitch([("go", 10.05, 10.20)], [("go", 0.78, 0.99)]) == ["go", "go"])
    // A re-recognition of the same word with small timestamp drift is still one word.
    #expect(stitch([("Hello", 10.04, 10.20)], [("hello,", 0.28, 0.45)]) == ["Hello"])
}

/// Slide the same pair of short words through the two-second overlap.
/// These are timed recognizer results, independent of a particular speech model.
@Test func distinctWordsSurviveAcrossTheOverlapWithoutDoublingDriftedMatches() {
    for slot in 1...35 {
        for gap in 1...14 {
            let first = Double(slot) * 0.05
            let second = first + 0.12 + Double(gap) * 0.05
            guard second <= 1.88 else { continue }
            func join(_ left: String, _ right: String) -> [String] {
                stitch([(left, 10 + first, 10 + first + 0.12)],
                       [(right, second, second + 0.12), ("send", 2.2, 2.45)])
            }
            #expect(join("do", "not") == ["do", "not", "send"])
            if second - first > 0.5 {
                #expect(join("go", "go") == ["go", "go", "send"])
            } else {
                let words = join("Review", "review!").map { $0.lowercased().filter(\.isLetter) }
                #expect(words == ["review", "send"])
            }
        }
    }
}
