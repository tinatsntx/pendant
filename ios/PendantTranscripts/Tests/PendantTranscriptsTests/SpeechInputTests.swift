import AVFoundation
import Foundation
@testable import PendantTranscripts
import Speech
import Testing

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
        let model = await SpeechAssetInstaller(locale: locale).status()
        print("Mac speech capability (en_US): analyzer device supported=\(SpeechTranscriber.isAvailable), assets=\(model)")
    }
    let legacy = SFSpeechRecognizer(locale: locale)
    print(
        "Mac speech capability (en_US): legacy on-device=\(legacy?.supportsOnDeviceRecognition ?? false),"
            + " available=\(legacy?.isAvailable ?? false),"
            + " authorization=\(SFSpeechRecognizer.authorizationStatus().rawValue)"
    )
}
#endif
