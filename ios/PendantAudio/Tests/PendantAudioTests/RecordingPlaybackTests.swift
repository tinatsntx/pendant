import AVFoundation
import Foundation
@testable import PendantAudioUI
import XCTest

final class RecordingPlaybackTests: XCTestCase {
    @MainActor
    func testHostCanSeekDuringPreparationAndWhilePaused() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        file.close()

        let playback = RecordingPlayback()
        playback.requestOffset(0.1)
        playback.requestOffset(0.75)
        try playback.load(url, rate: 1)
        XCTAssertTrue(playback.isReady)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.position, 0.75, accuracy: 1.0 / 16_000)
        playback.requestOffset(-10)
        XCTAssertEqual(playback.position, 0)
        playback.requestOffset(4)
        XCTAssertEqual(playback.position, playback.duration, accuracy: 1.0 / 16_000)
        playback.requestOffset(.nan)
        XCTAssertEqual(playback.position, playback.duration, accuracy: 1.0 / 16_000)
        await playback.trackPosition()
        playback.stop()
        XCTAssertFalse(playback.isReady)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.duration, 0)
        XCTAssertEqual(playback.position, 0)
    }
}
