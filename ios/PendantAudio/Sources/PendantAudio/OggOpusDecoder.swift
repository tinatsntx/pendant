import AudioToolbox
import AVFoundation
import Foundation

// Decoding imported Ogg Opus (parity plan phase 6a-3, docs/keeper-ai-design.md §22) with Apple's own Opus decoder, from
// any position, in bounded pieces. Nothing here writes a file: PCM lives only in the chunks the player has scheduled.

/// Half a second or so of decoded audio, handed from the decoder to the player and then owned by the output.
final class OggOpusPCMChunk: @unchecked Sendable {
    // Written only by the decoder before it is handed over; read only by the output after.
    let buffer: AVAudioPCMBuffer
    /// Seconds into the audio of its first frame.
    let start: TimeInterval

    init(buffer: AVAudioPCMBuffer, start: TimeInterval) {
        self.buffer = buffer
        self.start = start
    }

    var frames: Int { Int(buffer.frameLength) }
}

/// Decodes one checked stream (`OggOpusStream.scan`) to 48 kHz Float32 PCM from a position, a chunk at a time.
///
/// - **Timing.** It starts at the last seek point at least 80 ms before the position, decodes that pre-roll and drops
///   it, drops the stream's pre-skip, and stops at the end trim. Positions count the decoder's output frames from the
///   seek point, so nothing here assumes a packet length.
/// - **Damage.** A packet Apple's decoder rejects becomes silence for its length and the decoder starts again; when
///   more than a quarter of the packets so far (and more than two) fail, decoding stops with `.undecodable`.
/// - **Memory.** One compressed packet, one scratch buffer of 11,520 frames and the chunk being filled.
final class OggOpusPCMReader {
    /// Frames per chunk: about half a second.
    static let chunkFrames = 24_000
    private static let scratchFrames: AVAudioFrameCount = 11_520

    let info: OggOpusStreamInfo
    let format: AVAudioFormat
    private(set) var concealedPackets = 0
    private var packets: OggOpusPacketReader
    private let converter: AVAudioConverter
    private let input: OggOpusPacketInput
    private let scratch: AVAudioPCMBuffer
    private let gain: Float
    /// The first granule-clock sample to keep.
    private let keepFrom: Int64
    /// The granule-clock position of the next decoded frame.
    private var position: Int64
    private var decodedPackets = 0
    private var finished = false

    /// The PCM format chunks use for `channels`.
    static func format(channels: Int) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(OggOpusStreamInfo.sampleRate),
                      channels: AVAudioChannelCount(channels), interleaved: false)
    }

    init(source: any OggOpusByteSource, info: OggOpusStreamInfo, from time: TimeInterval,
         limits: OggOpusLimits = .standard) throws {
        // RFC 7845 §5.1: mapping family 0 is mono or stereo; Opus always decodes on the 48 kHz clock.
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(OggOpusStreamInfo.sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(info.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let format = Self.format(channels: info.channels),
              let opus = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: opus, to: format),
              let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.scratchFrames) else {
            throw OggOpusError.decoderUnavailable
        }
        let target = info.sample(at: time)
        let point = info.seekPoint(for: target)
        self.info = info
        self.format = format
        self.converter = converter
        self.scratch = scratch
        input = OggOpusPacketInput(format: opus, maximumPacketSize: limits.maximumPacketBytes)
        packets = OggOpusPacketReader(source: source, info: info, from: point, limits: limits)
        position = point.sample
        keepFrom = max(target, info.playableStart)
        gain = info.outputGainDecibels == 0 ? 1 : Float(pow(10, info.outputGainDecibels / 20))
    }

    /// The next chunk, or nil after the last. Throws `OggOpusError`, or `CancellationError` when its task is cancelled.
    func nextChunk() throws -> OggOpusPCMChunk? {
        guard !finished else { return nil }
        guard let chunk = AVAudioPCMBuffer(pcmFormat: format,
                                           frameCapacity: AVAudioFrameCount(Self.chunkFrames) + Self.scratchFrames) else {
            throw OggOpusError.decoderUnavailable
        }
        chunk.frameLength = 0
        var firstSample: Int64?

        // Places decoded frames (or silence, for nil) on the timeline and keeps those inside the playable range.
        func take(_ decoded: AVAudioPCMBuffer?, _ frames: Int) {
            let from = position
            position += Int64(frames)
            let lower = max(from, keepFrom)
            let upper = min(position, info.playableEnd)
            guard upper > lower, let output = chunk.floatChannelData else { return }
            let skip = Int(lower - from)
            let count = min(Int(upper - lower), Int(chunk.frameCapacity - chunk.frameLength))
            guard count > 0 else { return }
            if firstSample == nil { firstSample = lower }
            let at = Int(chunk.frameLength)
            for channel in 0..<info.channels {
                let target = output[channel].advanced(by: at)
                if let source = decoded?.floatChannelData?[channel] {
                    if gain == 1 {
                        target.update(from: source.advanced(by: skip), count: count)
                    } else {
                        for index in 0..<count { target[index] = source[skip + index] * gain }
                    }
                } else {
                    target.update(repeating: 0, count: count)
                }
            }
            chunk.frameLength += AVAudioFrameCount(count)
        }

        while Int(chunk.frameLength) < Self.chunkFrames {
            try Task.checkCancellation()
            guard position < info.playableEnd else {
                finished = true
                break
            }
            guard let packet = try packets.next() else {
                drain(take)
                finished = true
                break
            }
            decodedPackets += 1
            if try !decode(packet.data, packet.samples, take) {
                concealedPackets += 1
                guard concealedPackets <= 2 || concealedPackets * 4 <= decodedPackets else { throw OggOpusError.undecodable }
                take(nil, packet.samples)
                converter.reset()
            }
        }
        guard let firstSample, chunk.frameLength > 0 else { return nil }
        return OggOpusPCMChunk(buffer: chunk, start: info.time(at: firstSample))
    }

    /// Offers one packet, then signals that no more input is ready yet, so a rejection belongs to this packet.
    private func decode(_ packet: Data, _ samples: Int, _ take: (AVAudioPCMBuffer?, Int) -> Void) throws -> Bool {
        let input = self.input
        guard input.load(packet, samples) else { return false }
        repeat {
            try Task.checkCancellation()
            scratch.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: scratch, error: &error) { _, status in input.pull(status) }
            // Apple can consume a malformed packet and return .inputRanDry with no frames and no error, as the Pendant
            // decoder found (OpusDecoder.swift); that packet is treated as rejected.
            guard error == nil, status == .inputRanDry || status == .haveData, scratch.frameLength > 0,
                  !(input.pending && status == .inputRanDry) else {
                input.discard()
                return false
            }
            take(scratch, Int(scratch.frameLength))
        } while input.pending
        return true
    }

    /// At the end of the stream, collects what the decoder still holds.
    private func drain(_ take: (AVAudioPCMBuffer?, Int) -> Void) {
        for _ in 0..<64 {
            scratch.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: scratch, error: &error) { _, status in
                status.pointee = .endOfStream
                return nil
            }
            if status == .error || error != nil { return }
            let frames = Int(scratch.frameLength)
            if frames > 0 { take(scratch, frames) }
            if status != .haveData || frames == 0 { return }
        }
    }
}

/// Decodes for one run of the player, off the main actor, a chunk at a time. Each seek or restart makes a new one.
actor OggOpusDecodeWorker {
    private let source: any OggOpusByteSource
    private let info: OggOpusStreamInfo
    private let start: TimeInterval
    private var reader: OggOpusPCMReader?

    init(source: any OggOpusByteSource, info: OggOpusStreamInfo, start: TimeInterval) {
        self.source = source
        self.info = info
        self.start = start
    }

    func next() throws -> OggOpusPCMChunk? {
        if reader == nil { reader = try OggOpusPCMReader(source: source, info: info, from: start) }
        return try reader?.nextChunk()
    }
}

// The converter calls the input block synchronously, inside `convert`. Each reader owns one.
private final class OggOpusPacketInput: @unchecked Sendable {
    private let buffer: AVAudioCompressedBuffer
    private(set) var pending = false

    init(format: AVAudioFormat, maximumPacketSize: Int) {
        buffer = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: maximumPacketSize)
    }

    func load(_ data: Data, _ samples: Int) -> Bool {
        guard (1...buffer.maximumPacketSize).contains(data.count), let description = buffer.packetDescriptions else {
            return false
        }
        data.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        buffer.byteLength = UInt32(data.count)
        buffer.packetCount = 1
        description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: UInt32(samples),
                                                           mDataByteSize: UInt32(data.count))
        pending = true
        return true
    }

    func discard() { pending = false }

    func pull(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioCompressedBuffer? {
        guard pending else {
            status.pointee = .noDataNow
            return nil
        }
        pending = false
        status.pointee = .haveData
        return buffer
    }
}
