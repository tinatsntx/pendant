import XCTest
@testable import PendantAudio

final class PCMFrameBudgetTests: XCTestCase {
    func testTailTrimAndPaddingAtEachSupportedRate() {
        for frames in [320, 441] {
            var budget = PCMFrameBudget(packetCount: 3, framesPerPacket: frames)
            XCTAssertEqual(budget.take(frames - 17, through: 1), frames - 17)
            XCTAssertEqual(budget.take(frames, through: 2), frames)
            XCTAssertEqual(budget.missingFrames(through: 2), 17)
            XCTAssertEqual(budget.take(100, through: 2), 17)
            XCTAssertEqual(budget.take(frames - 7, through: 3), frames - 7)
            XCTAssertEqual(budget.missingFrames(through: 3), 7)
            XCTAssertEqual(budget.take(frames, through: 3), 7)
            XCTAssertEqual(budget.writtenFrames, 3 * frames)
            XCTAssertEqual(budget.take(frames, through: 3), 0)
            XCTAssertEqual(budget.concealedPackets, 0)
        }
    }

    func testLossOccupiesAFullSlotAfterDelayedOutput() {
        var budget = PCMFrameBudget(packetCount: 4, framesPerPacket: 320)
        XCTAssertEqual(budget.take(300, through: 1), 300)
        XCTAssertTrue(budget.recordLoss())
        XCTAssertEqual(budget.take(8_192, through: 1), 20)
        XCTAssertEqual(budget.take(8_192, through: 2), 320)
        XCTAssertEqual(budget.take(8_192, through: 4), 640)
        XCTAssertEqual(budget.concealedPackets, 1)
    }

    func testLossLimitUsesTheWholeRecording() {
        var longer = PCMFrameBudget(packetCount: 12, framesPerPacket: 320)
        for _ in 0..<3 { XCTAssertTrue(longer.recordLoss()) }
        XCTAssertFalse(longer.recordLoss())
        XCTAssertEqual(longer.concealedPackets, 4)
        var short = PCMFrameBudget(packetCount: 2, framesPerPacket: 320)
        XCTAssertTrue(short.recordLoss())
        XCTAssertFalse(short.recordLoss())
        var single = PCMFrameBudget(packetCount: 1, framesPerPacket: 320)
        XCTAssertFalse(single.recordLoss())
    }
}
