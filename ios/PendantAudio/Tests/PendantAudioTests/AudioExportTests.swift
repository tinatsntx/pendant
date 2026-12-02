import AudioToolbox
import AVFoundation
import Foundation
import PendantCore
@testable import PendantAudio
import XCTest

final class AudioExportTests: XCTestCase {
    func testAppleOpusRoundTrip() throws {
        let packets = try encodeTone(opusRate: 16_000)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        var remaining = packets[...]
        var samples: [Float] = []
        try OpusDecoder.decode(packetCount: packets.count, format: format, nextPacket: { remaining.popFirst() }) { buffer in
            let mono = try XCTUnwrap(buffer.floatChannelData?[0])
            samples.append(contentsOf: UnsafeBufferPointer(start: mono, count: Int(buffer.frameLength)))
        }
        XCTAssertEqual(packets.count, 50)
        XCTAssertEqual(samples.count, 16_000)
        XCTAssertEqual(dominantFrequency(samples, sampleRate: 16_000), 440, accuracy: 2)
    }

    func testPCMExportsAreReadableAtPacketDuration() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        // Apple emits compatible packets with a 48 kHz Opus clock from the same 16 kHz tone.
        // The production decoder uses the Pendant's 16 kHz profile.
        let packets = try encodeTone(opusRate: 48_000)
        XCTAssertTrue(packets.allSatisfy(PendantOpus.supports), "Encoder TOCs: \(Set(packets.compactMap(\.first)))")
        try rig.capture(1, packets: Array(packets.prefix(25)))
        try rig.capture(2, offset: 500, packets: Array(packets.suffix(25)))
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let recording = try XCTUnwrap(index.refresh().recordings.first)
        XCTAssertEqual(recording.pageCount, 2)
        XCTAssertEqual(recording.duration, 1)
        let result = try index.exportM4AResult(recording)
        XCTAssertEqual(result.concealedPackets, 0)
        let m4a = result.url
        XCTAssertEqual(try AVAudioPlayer(contentsOf: m4a).duration, 1, accuracy: 1.0 / 16_000)
        let wav = try index.exportWAV(recording)
        let resampled = try index.exportWAV(recording, sampleRate: 22_050)
        for (url, rate, codec) in [(m4a, 16_000, kAudioFormatMPEG4AAC),
                                   (wav, 16_000, kAudioFormatLinearPCM),
                                   (resampled, 22_050, kAudioFormatLinearPCM)] {
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, codec)
            XCTAssertEqual(file.fileFormat.channelCount, 1)
            XCTAssertEqual(file.fileFormat.sampleRate, Double(rate))
            if codec == kAudioFormatLinearPCM {
                XCTAssertEqual(file.fileFormat.streamDescription.pointee.mBitsPerChannel, 16)
            }
            XCTAssertLessThanOrEqual(abs(file.length - Int64(rate)), 1)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(rate + 1)))
            try file.read(into: pcm)
            XCTAssertLessThanOrEqual(abs(Int(pcm.frameLength) - rate), 1)
            let mono = try XCTUnwrap(pcm.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: mono, count: Int(pcm.frameLength)))
            XCTAssertEqual(dominantFrequency(samples, sampleRate: rate), 440, accuracy: 2)
        }
        XCTAssertEqual(try index.exportM4A(recording), m4a)
        XCTAssertEqual(try index.exportWAV(recording), wav)
        XCTAssertThrowsError(try index.exportWAV(recording, sampleRate: 48_000))
    }

    func testRejectedPacketBecomesSilenceAndDecodingResumes() throws {
        var packets = try encodeTone(opusRate: 16_000)
        // Invalid frame-count byte (zero frames) in an Opus code-3 packet.
        packets[20] = Data([0xfb, 0])
        for rate in [16_000, 22_050] {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
            var remaining = packets[...]
            var samples: [Float] = []
            let concealed = try OpusDecoder.decode(packetCount: packets.count, format: format,
                                                   nextPacket: { remaining.popFirst() }) { buffer in
                let channel = try XCTUnwrap(buffer.floatChannelData?[0])
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            }
            let frames = rate / 50
            XCTAssertEqual(concealed, 1)
            XCTAssertEqual(samples.count, packets.count * frames)
            guard samples.count == packets.count * frames else { continue }
            XCTAssertTrue(samples[(18 * frames)..<(20 * frames)].contains { abs($0) > 0.02 })
            XCTAssertTrue(samples[(20 * frames)..<(21 * frames)].allSatisfy { $0 == 0 })
            XCTAssertTrue(samples[(22 * frames)..<(25 * frames)].contains { abs($0) > 0.02 })
        }
    }

    func testWAVExportWithDecodableCorruptPayload() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        var packets = try encodeTone(opusRate: 48_000)
        // Preserve the real TOC, but replace the encoded tone with deterministic junk.
        // Apple decodes this payload to PCM, so it contributes no silence replacement.
        let toc = try XCTUnwrap(packets[20].first)
        let damaged = Data([toc] + (1...39).map { UInt8(truncatingIfNeeded: $0 * 73 + 29) })
        XCTAssertNotEqual(damaged, packets[20])
        XCTAssertTrue(PendantOpus.supports(damaged))
        packets[20] = damaged
        try rig.capture(1, packets: packets)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let recording = try XCTUnwrap(index.refresh().recordings.first)
        for rate in [16_000, 22_050] {
            let result = try index.exportWAVResult(recording, sampleRate: rate)
            XCTAssertEqual(result.concealedPackets, 0)
            let file = try AVAudioFile(forReading: result.url)
            XCTAssertEqual(file.fileFormat.sampleRate, Double(rate))
            XCTAssertEqual(file.length, AVAudioFramePosition(rate))
        }
    }

    func testCachedExportRetainsConcealmentCount() throws {
        let rig = try SyntheticArchive()
        defer { rig.close() }
        try rig.capture(1, packets: Array(repeating: SyntheticArchive.packet, count: 4))
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let recording = try XCTUnwrap(index.refresh().recordings.first)
        let first = try index.cachedExport(recording, filenameSuffix: ".fixture") { url in
            try Data([1, 2, 3]).write(to: url)
            return 1
        }
        let cached = try index.cachedExport(recording, filenameSuffix: ".fixture") { _ in
            XCTFail("Expected the published file and its concealment count")
            return 0
        }
        XCTAssertEqual(cached, first)
        XCTAssertEqual(cached.concealedPackets, 1)
    }

    func testOggUsesOriginalPacketsFromCoreGoldenFixture() throws {
        struct Fixture: Decodable { let packets: [String] }
        let rig = try SyntheticArchive()
        defer { rig.close() }
        let fixtureURL = packageRoot.deletingLastPathComponent().appending(path:
            "PendantCore/Tests/PendantCoreTests/Fixtures/single_fragment_audio_page.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: fixtureURL))
        var assembler = FragmentReassembler()
        let hex = try XCTUnwrap(fixture.packets.first)
        let envelope = try Data(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return try XCTUnwrap(UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16))
        })
        let payload = try XCTUnwrap(assembler.receive(envelope))
        let raw = try XCTUnwrap(FlashPage.storageBuffers(in: payload).first)
        let source = FlashPage(storageBuffer: raw)
        XCTAssertEqual(source.classification, .unverified)
        try rig.capture(try XCTUnwrap(source.index), bytes: raw)
        let index = try RecordingIndex(archive: rig.archive, derivedRoot: rig.derivedRoot)
        let recording = try XCTUnwrap(index.refresh().recordings.first)
        XCTAssertEqual(recording.duration, 0.16, accuracy: 0.000_001)
        let url = try index.exportOgg(recording)
        let ogg = try Data(contentsOf: url)
        XCTAssertEqual(ogg, try OggOpus.mux(frames: source.frames))
        XCTAssertEqual(String(decoding: ogg.prefix(4), as: UTF8.self), "OggS")
        XCTAssertEqual(try index.exportOgg(recording), url)
    }

    private func encodeTone(opusRate: Double) throws -> [Data] {
        let inputFormat = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        var asbd = AudioStreamBasicDescription(
            mSampleRate: opusRate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(opusRate / 50), mBytesPerFrame: 0, mChannelsPerFrame: 1,
            mBitsPerChannel: 0, mReserved: 0
        )
        let opusFormat = try XCTUnwrap(AVAudioFormat(streamDescription: &asbd))
        let encoder = try XCTUnwrap(AVAudioConverter(from: inputFormat, to: opusFormat))
        encoder.bitRate = 24_000
        encoder.primeMethod = .none
        let source = ToneInput(format: inputFormat)
        let output = AVAudioCompressedBuffer(format: encoder.outputFormat, packetCapacity: 75,
                                             maximumPacketSize: encoder.maximumOutputPacketSize)
        var error: NSError?
        let status = encoder.convert(to: output, error: &error) { requested, status in
            source.fill(requested, status: status)
        }
        if let error { throw error }
        XCTAssertNotEqual(status, .error)
        XCTAssertGreaterThanOrEqual(output.packetCount, 50)
        let descriptions = try XCTUnwrap(output.packetDescriptions)
        // Discard the encoder's trailing padding packet.
        return (0..<min(50, Int(output.packetCount))).map { index in
            let packet = descriptions[index]
            return Data(bytes: output.data.advanced(by: Int(packet.mStartOffset)), count: Int(packet.mDataByteSize))
        }
    }

    private func dominantFrequency(_ samples: [Float], sampleRate: Int) -> Double {
        let count = sampleRate / 2
        let steady = samples.dropFirst(sampleRate / 4).prefix(count)
        let best = (200...300).map { bin in
            let step = 2 * Double.pi * Double(bin) / Double(count)
            var real = 0.0
            var imaginary = 0.0
            for (offset, sample) in steady.enumerated() {
                let phase = step * Double(offset)
                real += Double(sample) * cos(phase)
                imaginary += Double(sample) * sin(phase)
            }
            return (bin: bin, power: real * real + imaginary * imaginary)
        }.max { $0.power < $1.power }
        return Double(best?.bin ?? 0) * 2
    }
}

// The encoder pulls from this input serially during the synchronous convert call.
private final class ToneInput: @unchecked Sendable {
    private let format: AVAudioFormat
    private var cursor = 0

    init(format: AVAudioFormat) { self.format = format }

    func fill(_ requested: UInt32, status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
        let count = min(Int(requested), 16_000 - cursor)
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count)),
              let mono = buffer.floatChannelData?[0] else {
            status.pointee = .endOfStream
            return nil
        }
        buffer.frameLength = UInt32(count)
        for index in 0..<count {
            mono[index] = 0.4 * Float(sin(Double(cursor + index) * 440 * 2 * .pi / 16_000))
        }
        cursor += count
        status.pointee = .haveData
        return buffer
    }
}
