@testable import PendantTranscripts
import Testing

@Test func requestsStopWhenTheCursorReachesOrPassesTheWindow() {
    #expect(AudioReadBounds.frameCount(upTo: 4096, position: 6, end: 10) == 4)
    #expect(AudioReadBounds.frameCount(upTo: 4096, position: 10, end: 10) == 0)
    #expect(AudioReadBounds.frameCount(upTo: 4096, position: 11, end: 10) == 0)
    #expect(AudioReadBounds.frameCount(upTo: 4096, position: 0, end: .max) == 4096)
}

@Test func emptyReadOnlyCountsAsEOFWithinTheLastSourcePacket() {
    #expect(AudioReadBounds.isAtFileEnd(position: 99_999, length: 100_000, framesPerPacket: 0))
    #expect(AudioReadBounds.isAtFileEnd(position: 98_976, length: 100_000, framesPerPacket: 1024))
    #expect(!AudioReadBounds.isAtFileEnd(position: 98_975, length: 100_000, framesPerPacket: 1024))
    #expect(!AudioReadBounds.isAtFileEnd(position: 10_000, length: 100_000, framesPerPacket: 1))
}
