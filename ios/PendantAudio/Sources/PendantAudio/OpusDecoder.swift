import AudioToolbox
import AVFoundation
import Foundation

enum OpusDecoder {
    static func inputFormat() -> AVAudioFormat? {
        var stream = AudioStreamBasicDescription(
            mSampleRate: Double(PendantOpus.sampleRate), mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(PendantOpus.sampleRate / PendantOpus.packetsPerSecond),
            mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0
        )
        return AVAudioFormat(streamDescription: &stream)
    }

    /// Healthy packets share converter state, including across page boundaries.
    /// The result counts source packets replaced with 20 ms of PCM silence.
    @discardableResult
    static func decode(packetCount: Int, format: AVAudioFormat, nextPacket: () throws -> Data?,
                       write: (AVAudioPCMBuffer) throws -> Void) throws -> Int {
        guard let inputFormat = inputFormat(),
              let converter = AVAudioConverter(from: inputFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192),
              let samples = output.floatChannelData?[0] else { throw AudioError.codecUnavailable }
        let input = PacketInput(format: inputFormat)
        var budget = PCMFrameBudget(packetCount: packetCount,
                                    framesPerPacket: Int(format.sampleRate) / PendantOpus.packetsPerSecond)

        func writeOutput(through packets: Int) throws {
            let keep = budget.take(Int(output.frameLength), through: packets)
            if keep > 0 {
                output.frameLength = AVAudioFrameCount(keep)
                try write(output)
            }
        }

        func pad(through packets: Int) throws {
            while budget.missingFrames(through: packets) > 0 {
                try Task.checkCancellation()
                let count = budget.take(Int(output.frameCapacity), through: packets)
                samples.update(repeating: 0, count: count)
                output.frameLength = AVAudioFrameCount(count)
                try write(output)
            }
        }

        // Offer just one packet, then signal temporary input starvation. This makes a
        // rejection attributable to a source packet without reopening the healthy stream.
        func convertPacket(_ packet: Data, through packets: Int) throws -> Bool {
            guard try input.load(packet) else { return false }
            repeat {
                try Task.checkCancellation()
                output.frameLength = 0
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, status in input.pull(status) }
                guard error == nil, status == .inputRanDry || status == .haveData else { return false }
                // At both WAV rates, even the first healthy 20 ms packet produces PCM.
                // Apple can consume a malformed packet and return .inputRanDry with
                // zero frames and no NSError. That packet still needs its silence slot.
                guard output.frameLength > 0 else { return false }
                if input.pending && status == .inputRanDry { return false }
                try writeOutput(through: packets)
                if input.pending && budget.missingFrames(through: packets) == 0 { return false }
            } while input.pending
            return true
        }

        func finishRun(through packets: Int) throws {
            // SRC/decoder delay varies. Supply a bounded tail, then ask for any remaining
            // frames at EOF. Synthetic tail packets never count toward the source duration.
            let silence = Data([0xf8, 0xff, 0xfe])
            for _ in 0..<8 {
                if budget.missingFrames(through: packets) == 0 { break }
                if try !convertPacket(silence, through: packets) { break }
            }
            while budget.missingFrames(through: packets) > 0 {
                try Task.checkCancellation()
                output.frameLength = 0
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, status in
                    status.pointee = .endOfStream
                    return nil
                }
                if status == .error || error != nil { break }
                let length = output.frameLength
                try writeOutput(through: packets)
                if status != .haveData || length == 0 { break }
            }
            try pad(through: packets)
        }

        for offset in 0..<packetCount {
            try Task.checkCancellation()
            guard let packet = try nextPacket() else { throw AudioError.decodingFailed }
            if try !convertPacket(packet, through: offset + 1) {
                guard budget.recordLoss() else { throw AudioError.tooManyDamagedPackets }
                // Drain the healthy prefix if this converter can still supply it. Then
                // silence the rejected packet's entire slot before starting the next run.
                try finishRun(through: offset)
                try pad(through: offset + 1)
                converter.reset()
            }
        }
        try finishRun(through: packetCount)
        return budget.concealedPackets
    }

    // The input block is called synchronously. Each decoding call owns one buffer.
    private final class PacketInput: @unchecked Sendable {
        private let buffer: AVAudioCompressedBuffer
        private(set) var pending = false

        init(format: AVAudioFormat) {
            buffer = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: 1_275)
        }

        func load(_ data: Data) throws -> Bool {
            guard (1...buffer.maximumPacketSize).contains(data.count) else { return false }
            guard let description = buffer.packetDescriptions else { throw AudioError.codecUnavailable }
            data.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: data.count)
            buffer.byteLength = UInt32(data.count)
            buffer.packetCount = 1
            description.pointee = AudioStreamPacketDescription(
                mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count)
            )
            pending = true
            return true
        }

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
}
