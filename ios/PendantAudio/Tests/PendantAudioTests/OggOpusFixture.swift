import AudioToolbox
import AVFoundation
import Foundation
@testable import PendantAudio
import XCTest

// Synthetic Ogg Opus streams for the imported-audio tests (phase 6a-3). The pages are laid out here independently of
// the production reader: lacing per RFC 3533 §5-6 and a bitwise CRC, not the reader's table. Packets are either
// structural stand-ins (a TOC byte and filler, for layout and timing) or real Opus packets from Apple's encoder (for
// decoding). No real recording is used.

/// One audio packet and its length on the 48 kHz clock.
struct FixturePacket {
    let data: Data
    let samples: Int
}

/// A 20 ms CELT fullband packet (TOC 0xF8: config 31, code 0) with filler, distinct per `index`.
func stubPacket(_ index: Int, bytes: Int = 24) -> FixturePacket {
    FixturePacket(data: Data([0xF8]) + Data(repeating: UInt8(truncatingIfNeeded: index), count: max(0, bytes - 1)), samples: 960)
}

struct OggFixture {
    var serial: UInt32 = 0x5EED
    var channels: UInt8 = 1
    var preSkip: UInt16 = 312
    var gainQ8: Int16 = 0
    var family: UInt8 = 0
    var version: UInt8 = 1
    /// Granule-clock position of the first audio sample.
    var base: Int64 = 0
    /// Samples cut from the end with the last page's granule.
    var endTrim: Int64 = 0
    /// Lacing values per audio page; packets longer than a page's room continue on the next one.
    var segmentsPerPage = 255
    var endOfStream = true
    var head: Data?
    var tags: Data?

    func opusHead() -> Data {
        if let head { return head }
        var data = Data("OpusHead".utf8)
        data.append(contentsOf: [version, channels])
        data.append(little(preSkip))
        data.append(little(UInt32(16_000)))
        data.append(little(gainQ8))
        data.append(family)
        return data
    }

    func opusTags() -> Data {
        if let tags { return tags }
        let vendor = Data("synthetic fixture".utf8)
        return Data("OpusTags".utf8) + little(UInt32(vendor.count)) + vendor + little(UInt32(0))
    }

    /// The whole file, and each audio page's byte offset.
    func build(_ packets: [FixturePacket]) -> (data: Data, audioPages: [Int]) {
        var output = Self.page(segments: Self.laces(opusHead()), body: opusHead(), flags: 0x02, granule: 0, serial: serial, sequence: 0)
        output += Self.page(segments: Self.laces(opusTags()), body: opusTags(), flags: 0, granule: 0, serial: serial, sequence: 1)
        // Every lacing value with its bytes, and the packet it ends, if any.
        var segments: [(lace: UInt8, bytes: Data, ends: Int?)] = []
        for (index, packet) in packets.enumerated() {
            let laces = Self.laces(packet.data)
            var offset = 0
            for (position, lace) in laces.enumerated() {
                let bytes = packet.data.subdata(in: offset..<(offset + Int(lace)))
                offset += Int(lace)
                segments.append((lace, bytes, position == laces.count - 1 ? index : nil))
            }
        }
        var sequence: UInt32 = 2
        var completed: Int64 = 0
        var continued = false
        var pages: [Int] = []
        var start = 0
        let total = packets.reduce(Int64(0)) { $0 + Int64($1.samples) }
        while start < segments.count {
            let slice = segments[start..<min(segments.count, start + segmentsPerPage)]
            start += slice.count
            var ended = false
            for segment in slice where segment.ends != nil {
                completed += Int64(packets[segment.ends!].samples)
                ended = true
            }
            let last = start == segments.count
            var granule: UInt64 = ended ? UInt64(base + completed) : UInt64.max
            if last && ended { granule = UInt64(base + total - endTrim) }
            var flags: UInt8 = continued ? 0x01 : 0
            if last && endOfStream { flags |= 0x04 }
            pages.append(output.count)
            output += Self.page(segments: slice.map(\.lace), body: slice.reduce(Data()) { $0 + $1.bytes }, flags: flags,
                                granule: granule, serial: serial, sequence: sequence)
            sequence += 1
            continued = slice.last.map { $0.lace == 255 } ?? false
        }
        return (output, pages)
    }

    /// RFC 3533 §5: 255s, then the remainder, which is 0 when the packet is a multiple of 255 bytes.
    static func laces(_ packet: Data) -> [UInt8] {
        Array(repeating: 255, count: packet.count / 255) + [UInt8(packet.count % 255)]
    }

    static func page(segments: [UInt8], body: Data, flags: UInt8, granule: UInt64, serial: UInt32, sequence: UInt32) -> Data {
        var bytes = Data("OggS".utf8) + Data([0, flags]) + little(granule) + little(serial) + little(sequence)
        bytes += Data(repeating: 0, count: 4)
        bytes.append(UInt8(segments.count))
        bytes += Data(segments)
        bytes += body
        bytes.replaceSubrange(22..<26, with: little(bitwiseCRC(bytes)))
        return bytes
    }

    /// RFC 3533 §6: polynomial 0x04c11db7, computed bit by bit over a page whose checksum field is zero.
    static func bitwiseCRC(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04c1_1db7 : crc << 1 }
        }
        return crc
    }

    /// `file` with the page at `offset` changed and its checksum made right again, so only the change is wrong.
    static func patch(_ file: Data, page offset: Int, _ change: (inout Data) -> Void) -> Data {
        let segments = Int(file[offset + 26])
        let body = file[(offset + 27)..<(offset + 27 + segments)].reduce(0) { $0 + Int($1) }
        let range = offset..<(offset + 27 + segments + body)
        var page = Data(file[range])
        change(&page)
        page.replaceSubrange(22..<26, with: Data(repeating: 0, count: 4))
        page.replaceSubrange(22..<26, with: little(bitwiseCRC(page)))
        var patched = file
        patched.replaceSubrange(range, with: page)
        return patched
    }

    /// `file` without the page at `offset`.
    static func removing(_ file: Data, page offset: Int) -> Data {
        let segments = Int(file[offset + 26])
        let body = file[(offset + 27)..<(offset + 27 + segments)].reduce(0) { $0 + Int($1) }
        var trimmed = file
        trimmed.removeSubrange(offset..<(offset + 27 + segments + body))
        return trimmed
    }
}

func little<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}

/// An Ogg Opus file held in memory, read in pieces of at most `pieceLimit` bytes, recording the largest read asked for.
final class MemorySource: OggOpusByteSource, @unchecked Sendable {
    let data: Data
    let pieceLimit: Int
    private let lock = NSLock()
    private var largest = 0

    init(_ data: Data, pieceLimit: Int = .max) {
        self.data = data
        self.pieceLimit = pieceLimit
    }

    var byteCount: Int64 { Int64(data.count) }
    var largestRead: Int { lock.withLock { largest } }

    func read(at offset: Int64, maximum: Int) throws -> Data {
        lock.withLock { largest = max(largest, maximum) }
        guard offset >= 0, offset <= byteCount, maximum > 0 else { throw OggOpusError.unreadable }
        let start = Int(offset)
        let end = min(data.count, start + min(maximum, pieceLimit))
        return data.subdata(in: start..<end)
    }
}

/// Real Opus packets for `seconds` of a 440 Hz tone at 48 kHz, from Apple's encoder.
func encodedTone(seconds: Int, channels: Int = 1, packetFrames: Int = 960) throws -> [FixturePacket] {
    let rate = 48_000
    let frames = rate * seconds
    let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)))
    var description = AudioStreamBasicDescription(
        mSampleRate: Double(rate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
        mFramesPerPacket: UInt32(packetFrames),
        mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
    let opus = try XCTUnwrap(AVAudioFormat(streamDescription: &description))
    let encoder = try XCTUnwrap(AVAudioConverter(from: input, to: opus))
    encoder.bitRate = 32_000 * channels
    encoder.primeMethod = .none
    let tone = ToneSource(format: input, frames: frames)
    let wanted = frames / packetFrames
    let output = AVAudioCompressedBuffer(format: encoder.outputFormat, packetCapacity: AVAudioPacketCount(wanted + 8),
                                         maximumPacketSize: encoder.maximumOutputPacketSize)
    var error: NSError?
    let status = encoder.convert(to: output, error: &error) { requested, status in tone.fill(requested, status: status) }
    if let error { throw error }
    XCTAssertNotEqual(status, .error)
    let descriptions = try XCTUnwrap(output.packetDescriptions)
    XCTAssertGreaterThanOrEqual(Int(output.packetCount), wanted)
    return (0..<min(wanted, Int(output.packetCount))).map { index in
        let packet = descriptions[index]
        let data = Data(bytes: output.data.advanced(by: Int(packet.mStartOffset)), count: Int(packet.mDataByteSize))
        return FixturePacket(data: data, samples: OpusPacketTiming.samples(data) ?? 0)
    }
}

// The encoder pulls from this input serially during the synchronous convert call.
private final class ToneSource: @unchecked Sendable {
    private let format: AVAudioFormat
    private let frames: Int
    private var cursor = 0

    init(format: AVAudioFormat, frames: Int) {
        self.format = format
        self.frames = frames
    }

    func fill(_ requested: UInt32, status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
        let count = min(Int(requested), frames - cursor)
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count)),
              let channels = buffer.floatChannelData else {
            status.pointee = .endOfStream
            return nil
        }
        buffer.frameLength = UInt32(count)
        for channel in 0..<Int(format.channelCount) {
            for index in 0..<count {
                channels[channel][index] = 0.4 * Float(sin(Double(cursor + index) * 440 * 2 * .pi / 48_000))
            }
        }
        cursor += count
        status.pointee = .haveData
        return buffer
    }
}

/// Every sample of channel 0 from a reader, to the end.
func decodeAll(_ reader: OggOpusPCMReader) throws -> (samples: [Float], starts: [TimeInterval]) {
    var samples: [Float] = []
    var starts: [TimeInterval] = []
    while let chunk = try reader.nextChunk() {
        starts.append(chunk.start)
        let channel = try XCTUnwrap(chunk.buffer.floatChannelData?[0])
        samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: chunk.frames))
    }
    return (samples, starts)
}

/// The strongest frequency between 200 and 700 Hz in a steady stretch, to 2 Hz.
func strongestFrequency(_ samples: ArraySlice<Float>, sampleRate: Int) -> Double {
    let count = samples.count
    let best = (100...350).map { bin -> (bin: Int, power: Double) in
        let frequency = Double(bin) * 2
        let step = 2 * Double.pi * frequency / Double(sampleRate)
        var real = 0.0
        var imaginary = 0.0
        for (offset, sample) in samples.enumerated() {
            let phase = step * Double(offset)
            real += Double(sample) * cos(phase)
            imaginary += Double(sample) * sin(phase)
        }
        return (bin, (real * real + imaginary * imaginary) / Double(count))
    }.max { $0.power < $1.power }
    return Double(best?.bin ?? 0) * 2
}
