import AVFoundation
import Foundation
@testable import PendantAudio
import XCTest

// The imported-audio player (phase 6a-3) with a stand-in output: no audio hardware, session or sound is used.
@MainActor
final class OggOpusPlayerTests: XCTestCase {
    func testPreparingLoadsWithoutPlaying() async throws {
        let (player, outputs) = makePlayer()
        let source = try toneSource(seconds: 2)
        let info = try OggOpusStream.scan(source)
        player.prepare { source }
        XCTAssertEqual(player.phase, .preparing)
        await waitFor("ready") { player.phase == .ready }
        XCTAssertEqual(player.duration, info.duration)
        XCTAssertEqual(player.position, 0)
        XCTAssertFalse(player.isPlaying)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(outputs.made.isEmpty, "Nothing should play, or even claim audio, before Play")
    }

    func testPlaysToTheEndKeepingAtMostThreeChunksAhead() async throws {
        let (player, outputs) = makePlayer()
        let source = try toneSource(seconds: 3)
        player.prepare { source }
        await waitFor("ready") { player.phase == .ready }
        player.play()
        XCTAssertEqual(player.phase, .playing)
        let output = try XCTUnwrap(outputs.made.last)
        XCTAssertEqual(output.formats.map(\.sampleRate), [48_000])
        await waitFor("three chunks") { output.scheduled.count == 3 }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(output.scheduled.count, 3, "Decoding must wait for the output")
        XCTAssertEqual(output.plays, 1)
        XCTAssertEqual(output.scheduled.first?.start, 0)
        await playOut(player, output)
        XCTAssertEqual(player.phase, .ready)
        XCTAssertTrue(player.atEnd)
        XCTAssertEqual(player.position, player.duration)
        XCTAssertGreaterThanOrEqual(output.releases, 1)
        let frames = output.scheduled.reduce(0) { $0 + $1.frames }
        XCTAssertLessThanOrEqual(abs(frames - Int(player.duration * 48_000)), 960)
        for (earlier, later) in zip(output.scheduled, output.scheduled.dropFirst()) {
            XCTAssertEqual(later.start, earlier.start + Double(earlier.frames) / 48_000, accuracy: 1e-9)
        }
        // Play again starts from the beginning.
        let before = output.scheduled.count
        player.play()
        await waitFor("restart") { output.scheduled.count > before }
        XCTAssertEqual(output.scheduled[before].start, 0)
        player.close()
    }

    func testPauseKeepsThePositionAndResumeDecodesFromIt() async throws {
        let (player, outputs) = makePlayer()
        let source = try toneSource(seconds: 3)
        player.prepare { source }
        await waitFor("ready") { player.phase == .ready }
        player.play()
        let output = try XCTUnwrap(outputs.made.last)
        await waitFor("a chunk") { !output.scheduled.isEmpty }
        output.renderedTime = 0.75
        player.pause()
        XCTAssertEqual(player.phase, .ready)
        XCTAssertEqual(player.position, 0.75, accuracy: 1e-9)
        XCTAssertEqual(output.releases, 1)
        let before = output.scheduled.count
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(output.scheduled.count, before, "A paused run must not keep decoding")
        player.play()
        await waitFor("resume") { output.scheduled.count > before }
        XCTAssertEqual(output.scheduled[before].start, 0.75, accuracy: 1e-9)
        player.close()
    }

    func testSeekingWhilePlayingDropsTheOldRunAndItsLateCompletions() async throws {
        let (player, outputs) = makePlayer()
        let source = try toneSource(seconds: 5)
        player.prepare { source }
        await waitFor("ready") { player.phase == .ready }
        player.play()
        let output = try XCTUnwrap(outputs.made.last)
        await waitFor("three chunks") { output.scheduled.count == 3 }
        let resets = output.resets
        // The output's reset reports the three dropped chunks as finished; those reports are stale.
        player.seek(to: 1.25)
        XCTAssertEqual(output.resets, resets + 1)
        await waitFor("refill") { output.scheduled.count == 6 }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(output.scheduled.count, 6, "Stale completions must not open room for more chunks")
        XCTAssertEqual(output.scheduled[3].start, 1.25, accuracy: 1e-9)
        output.renderedTime = 0.5
        player.skip(by: -30)
        XCTAssertEqual(player.position, 0)
        player.close()
    }

    func testSeekingAndStoppingWhileReady() async throws {
        let (player, _) = makePlayer()
        let source = try toneSource(seconds: 2)
        player.prepare { source }
        await waitFor("ready") { player.phase == .ready }
        player.seek(to: 1.5)
        XCTAssertEqual(player.position, 1.5)
        player.seek(to: .nan)
        XCTAssertEqual(player.position, 1.5)
        player.seek(to: -4)
        XCTAssertEqual(player.position, 0)
        player.seek(to: 1_000)
        XCTAssertEqual(player.position, player.duration)
        player.skip(by: -0.5)
        XCTAssertEqual(player.position, player.duration - 0.5, accuracy: 1e-9)
        player.stop()
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(player.phase, .ready)
    }

    func testALaterPrepareWinsAndCloseDropsAPendingOne() async throws {
        let (player, _) = makePlayer()
        let short = MemorySource(OggFixture().build((0..<50).map { stubPacket($0) }).data)
        let long = MemorySource(OggFixture().build((0..<150).map { stubPacket($0) }).data)
        let shortInfo = try OggOpusStream.scan(short)
        player.prepare {
            await OggOpusPlayerTests.ignoringCancellation(for: .milliseconds(300))
            return long
        }
        player.prepare { short }
        await waitFor("ready") { player.phase == .ready }
        XCTAssertEqual(player.duration, shortInfo.duration)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(player.duration, shortInfo.duration, "The earlier, slower prepare must not replace the later one")

        player.prepare {
            await OggOpusPlayerTests.ignoringCancellation(for: .milliseconds(300))
            return long
        }
        player.close()
        XCTAssertEqual(player.phase, .idle)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(player.phase, .idle)
        XCTAssertEqual(player.duration, 0)
    }

    func testPreparingAgainWhilePlayingStopsTheFirstStream() async throws {
        let (player, outputs) = makePlayer()
        let first = try toneSource(seconds: 2)
        player.prepare { first }
        await waitFor("ready") { player.phase == .ready }
        player.play()
        let output = try XCTUnwrap(outputs.made.last)
        await waitFor("a chunk") { !output.scheduled.isEmpty }
        player.prepare { first }
        XCTAssertEqual(output.shutdowns, 1)
        XCTAssertTrue(output.pending.isEmpty)
        await waitFor("ready again") { player.phase == .ready }
        XCTAssertEqual(player.position, 0)
    }

    func testFailuresShowOnlyFixedText() async throws {
        let (player, _) = makePlayer()
        player.prepare { throw OggOpusFailure("This audio window is no longer in Keeper.") }
        await waitFor("failure") { player.phase != .preparing }
        XCTAssertEqual(player.phase, .failed(OggOpusFailure("This audio window is no longer in Keeper.")))

        player.prepare {
            throw NSError(domain: "test", code: 2, userInfo: [NSLocalizedDescriptionKey: "/private/var/mobile/secret.ogg"])
        }
        await waitFor("failure") { player.phase != .preparing }
        XCTAssertEqual(player.phase, .failed(.generic))
        XCTAssertFalse(OggOpusFailure.generic.message.contains("/"))

        let notOgg = MemorySource(Data(repeating: 0x41, count: 64))
        player.prepare { notOgg }
        await waitFor("failure") { player.phase != .preparing }
        XCTAssertEqual(player.phase, .failed(OggOpusFailure.from(OggOpusError.notOgg)))
        player.play()
        XCTAssertNotEqual(player.phase, .playing)
    }

    func testSuspendPausesAndReleasesTheAudio() async throws {
        let (player, outputs) = makePlayer()
        let source = try toneSource(seconds: 2)
        player.prepare { source }
        await waitFor("ready") { player.phase == .ready }
        player.play()
        let output = try XCTUnwrap(outputs.made.last)
        await waitFor("a chunk") { !output.scheduled.isEmpty }
        player.suspend()
        XCTAssertEqual(player.phase, .ready)
        XCTAssertEqual(output.shutdowns, 1)
        player.play()
        XCTAssertEqual(outputs.made.count, 2, "A fresh output after suspending")
        player.close()

        player.prepare {
            await OggOpusPlayerTests.ignoringCancellation(for: .milliseconds(300))
            return source
        }
        player.suspend()
        XCTAssertEqual(player.phase, .idle)
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(player.phase, .idle)
    }

    func testPausesByThemselvesNeverResume() async throws {
        for reason in [OggOpusPause.interrupted, .routeLost, .audioReset] {
            let (player, outputs) = makePlayer()
            let source = try toneSource(seconds: 2)
            player.prepare { source }
            await waitFor("ready") { player.phase == .ready }
            player.play()
            let output = try XCTUnwrap(outputs.made.last)
            await waitFor("a chunk") { !output.scheduled.isEmpty }
            output.onPause?(reason)
            XCTAssertEqual(player.phase, .ready)
            XCTAssertEqual(player.message, reason.message)
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(player.phase, .ready)
            XCTAssertEqual(output.plays, 1)
            XCTAssertEqual(output.shutdowns, reason == .audioReset ? 1 : 0)
            player.close()
        }
    }

    func testAnOutputThatWontStartLeavesItReady() async throws {
        let (player, outputs) = makePlayer()
        outputs.startError = CocoaError(.featureUnsupported)
        let source = try toneSource(seconds: 1)
        player.prepare { source }
        await waitFor("ready") { player.phase == .ready }
        player.play()
        XCTAssertEqual(player.phase, .ready)
        XCTAssertEqual(player.message, "The audio couldn't start. Try again.")
        XCTAssertEqual(outputs.made.last?.releases, 1)
        XCTAssertEqual(outputs.made.last?.scheduled.count, 0)
    }

    func testOggOpusSourcesReadOnlyTheirByteSource() throws {
        let folder = packageRoot.appending(path: "Sources/PendantAudio")
        for name in ["OggOpusStream.swift", "OggOpusDecoder.swift", "OggOpusPlayer.swift"] {
            // Code only: comments may name the files and types they are not.
            let code = try String(contentsOf: folder.appending(path: name), encoding: .utf8)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
                .joined(separator: "\n")
            XCTAssertTrue(code.contains("OggOpus"), name)
            for word in ["URL", "FileManager", "FileHandle", "fopen", "write(", "AVAudioFile", "AVAudioPlayer(",
                         "AVAsset", "ShareLink", "UIActivity", "UIPasteboard", "UserDefaults", "print(", "NSLog", "os_log",
                         "Logger", "OpusDecoder.", "PendantOpus", "MPNowPlaying", "MPRemoteCommand"] {
                XCTAssertFalse(code.contains(word), "\(name) must not use \(word)")
            }
        }
    }

    // MARK: Helpers

    private func makePlayer() -> (OggOpusPlayer, FakeOutputs) {
        let outputs = FakeOutputs()
        return (OggOpusPlayer(output: { outputs.make() }), outputs)
    }

    private func toneSource(seconds: Int) throws -> MemorySource {
        var fixture = OggFixture()
        fixture.segmentsPerPage = 40
        return MemorySource(fixture.build(try encodedTone(seconds: seconds)).data)
    }

    /// Finishes queued chunks one at a time until playback stops.
    private func playOut(_ player: OggOpusPlayer, _ output: FakeOutput) async {
        let deadline = Date().addingTimeInterval(20)
        while player.phase == .playing && Date() < deadline {
            output.finishOldest()
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotEqual(player.phase, .playing, "Timed out playing out")
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for \(what)")
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// A slow open that finishes even when cancelled, so only the player's tickets can drop its result.
    nonisolated private static func ignoringCancellation(for duration: Duration) async {
        let end = ContinuousClock.now.advanced(by: duration)
        while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
    }
}

@MainActor
private final class FakeOutputs {
    private(set) var made: [FakeOutput] = []
    var startError: (any Error)?

    func make() -> any OggOpusOutput {
        let output = FakeOutput()
        output.startError = startError
        made.append(output)
        return output
    }
}

/// Records what the player asks for. Like the real output, `reset` reports every dropped chunk as finished.
@MainActor
private final class FakeOutput: OggOpusOutput {
    var onPause: (@MainActor (OggOpusPause) -> Void)?
    var renderedTime: TimeInterval = 0
    var startError: (any Error)?
    private(set) var formats: [AVAudioFormat] = []
    private(set) var scheduled: [OggOpusPCMChunk] = []
    private(set) var pending: [@Sendable () -> Void] = []
    private(set) var plays = 0
    private(set) var resets = 0
    private(set) var releases = 0
    private(set) var shutdowns = 0

    func start(format: AVAudioFormat) throws {
        if let startError { throw startError }
        formats.append(format)
    }

    func schedule(_ chunk: OggOpusPCMChunk, played: @escaping @Sendable () -> Void) {
        scheduled.append(chunk)
        pending.append(played)
    }

    func play() { plays += 1 }

    func reset() {
        resets += 1
        renderedTime = 0
        let dropped = pending
        pending = []
        for played in dropped { played() }
    }

    func release() { releases += 1 }

    func shutdown() {
        shutdowns += 1
        onPause = nil
    }

    func finishOldest() {
        guard !pending.isEmpty else { return }
        pending.removeFirst()()
    }
}
