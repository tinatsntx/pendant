import AVFoundation
import Foundation
@testable import PendantTranscripts
import Speech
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

@Test func audioInputConvertsAndBoundsAStereoWindow() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "synthetic.wav")
    let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let mono = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    do {
        var settings = stereo.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let output = try AVAudioFile(forWriting: url, settings: settings)
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 48_000))
        samples.frameLength = 48_000
        let channels = try #require(samples.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<Int(samples.frameLength) {
                channels[channel][frame] = Float(sin(2 * Double.pi * 440 * Double(frame) / 48_000)) * 0.25
            }
        }
        try output.write(from: samples)
    }

    let file = try AVAudioFile(forReading: url)
    let input = try AudioInput(file: file, format: mono, startFrame: 12_000, endFrame: 36_000)
    var outputFrames: AVAudioFrameCount = 0
    while let buffer = try input.next() {
        #expect(buffer.format == mono)
        outputFrames += buffer.frameLength
    }
    #expect(abs(Int(outputFrames) - 8_000) <= 2)
    #expect(file.framePosition == 36_000)
}

#if os(macOS)
@Test func reportMacSpeechAvailability() async {
    let locale = Locale(identifier: "en_US")
    if #available(macOS 26, *) {
        let installed = await AnalyzerSpeech.installedLocale(for: locale) != nil
        print("Mac speech capability (en_US): analyzer device supported=\(SpeechTranscriber.isAvailable), assets usable=\(installed)")
    }
    let legacy = SFSpeechRecognizer(locale: locale)
    print(
        "Mac speech capability (en_US): legacy on-device=\(legacy?.supportsOnDeviceRecognition ?? false),"
            + " available=\(legacy?.isAvailable ?? false),"
            + " authorization=\(SFSpeechRecognizer.authorizationStatus().rawValue)"
    )
}
#endif
