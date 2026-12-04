import Foundation
import Testing
@testable import PendantModels

// Issue 19 tests for APIs the fix adds, so they do not compile on 9f5298f.

/// Finding 1: the test reply AI settings keeps is capped at its first 4 KiB, marked when cut short.
@Suite struct BoundedTestReplyTests {
    @Test func aLongReplyKeepsItsFirstFourKiB() {
        var reply = BoundedText(limit: BoundedText.testReplyLimit)
        #expect(BoundedText.testReplyLimit == 4_096)
        for _ in 0..<10_000 { reply.append("synthetic reply text ") }
        #expect(reply.isTruncated)
        #expect(reply.text.utf8.count <= 4_096)
        #expect(reply.text.utf8.count > 4_000)
        #expect(reply.display == reply.text + BoundedText.truncationMarker)
        #expect(reply.text.hasPrefix("synthetic reply text synthetic"))
        // Later text is dropped once something was.
        reply.append("x")
        #expect(!reply.text.hasSuffix("x"))
    }

    @Test func aShortReplyIsKeptWhole() {
        var reply = BoundedText(limit: 16)
        #expect(reply.isEmpty)
        reply.append("short")
        reply.append(" reply")
        #expect(reply.display == "short reply")
        #expect(!reply.isTruncated)
        reply.append("12345")
        #expect(reply.display == "short reply12345")
        reply.append("6")
        #expect(reply.isTruncated)
        #expect(reply.display == "short reply12345" + BoundedText.truncationMarker)
    }

    /// The cut falls between whole characters, never inside a multibyte one.
    @Test func theCutKeepsWholeCharacters() {
        var reply = BoundedText(limit: 5)
        reply.append("ab😀c")   // 2 + 4 + 1 bytes
        #expect(reply.text == "ab")
        #expect(reply.isTruncated)
        var exact = BoundedText(limit: 6)
        exact.append("ab😀c")
        #expect(exact.text == "ab😀")
        // One huge chunk is cut without being kept.
        var huge = BoundedText()
        huge.append(String(repeating: "k", count: 1 << 20))
        #expect(huge.text.utf8.count == 4_096)
    }
}

/// Also noted in finding 1: the parser hands over one event at a time, however many a chunk holds.
@Suite struct OneEventAtATimeTests {
    @Test func aChunkOfManyEventsGivesOneAtATime() throws {
        let chunk = Data(String(repeating: "data: x\n\n", count: 10_000).utf8)
        var parser = ServerSentEventParser()
        var index = chunk.startIndex
        var count = 0
        var lastIndex = index
        while let event = try parser.next(in: chunk, from: &index) {
            #expect(event == ServerSentEvent(data: "x"))
            // Each call reads exactly one event's bytes.
            #expect(chunk.distance(from: lastIndex, to: index) == 9)
            lastIndex = index
            count += 1
        }
        #expect(count == 10_000)
        #expect(index == chunk.endIndex)
        #expect(!parser.hasPartialEvent)
    }

    /// Events split across chunks, and chunks that are slices, give the same events as `feed`.
    @Test func theSameEventsAsFeed() throws {
        let text = "event: a\r\ndata: one\r\n\r\n: keep-alive\ndata: two\ndata: three\n\ndata: €uro\r\r" + "data: tail"
        let bytes = Array(text.utf8)
        var whole = ServerSentEventParser()
        let expected = try whole.feed(bytes)
        for size in 1...bytes.count {
            var parser = ServerSentEventParser()
            var events: [ServerSentEvent] = []
            for start in stride(from: 0, to: bytes.count, by: size) {
                let slice = Data(bytes)[start..<min(start + size, bytes.count)]
                var index = slice.startIndex
                while let event = try parser.next(in: slice, from: &index) { events.append(event) }
                #expect(index == slice.endIndex)
            }
            #expect(events == expected, "chunk size \(size)")
            #expect(parser.hasPartialEvent)
        }
        #expect(expected.map(\.data) == ["one", "two\nthree", "€uro"])
    }

    @Test func limitsStillApply() {
        var parser = ServerSentEventParser()
        let long = [UInt8](repeating: 0x61, count: ServerSentEventParser.maximumLineBytes + 1)
        var index = long.startIndex
        #expect(throws: ServerSentEventParser.ParseError.lineTooLong) { _ = try parser.next(in: long, from: &index) }
    }
}
