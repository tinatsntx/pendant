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

    /// Keep one converter for the whole run so inter-packet state survives page boundaries.
    static func decode(packetCount: Int, format: AVAudioFormat, nextPacket: @escaping () throws -> Data?,
                       write: (AVAudioPCMBuffer) throws -> Void) throws {
        guard let inputFormat = inputFormat(),
              let converter = AVAudioConverter(from: inputFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192) else {
            throw AudioError.codecUnavailable
        }
        let input = PacketInput(format: inputFormat, count: packetCount, nextPacket: nextPacket)
        let expected = Int((Double(packetCount) * format.sampleRate / Double(PendantOpus.packetsPerSecond)).rounded())
        var written = 0
        while true {
            try Task.checkCancellation()
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                input.fill(status)
            }
            if let failure = input.failure { throw failure }
            if let error { throw error }
            let length = Int(output.frameLength)
            let keep = min(length, expected - written)
            if keep > 0 {
                output.frameLength = AVAudioFrameCount(keep)
                try write(output)
                written += keep
            }
            switch status {
            case .endOfStream:
                guard input.consumed == packetCount, written == expected else { throw AudioError.decodingFailed }
                return
            case .haveData where length > 0:
                continue
            default:
                throw AudioError.decodingFailed
            }
        }
    }

    // The converter pulls input synchronously during convert. This state and its buffer
    // belong to one decoding call and are never shared by different converters.
    private final class PacketInput: @unchecked Sendable {
        private let buffer: AVAudioCompressedBuffer
        private let count: Int
        private let nextPacket: () throws -> Data?
        private var sentTail = false
        private(set) var consumed = 0
        private(set) var failure: (any Error)?

        init(format: AVAudioFormat, count: Int, nextPacket: @escaping () throws -> Data?) {
            buffer = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: 1_275)
            self.count = count
            self.nextPacket = nextPacket
        }

        func fill(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioCompressedBuffer? {
            status.pointee = .endOfStream
            guard failure == nil else { return nil }
            do {
                let packet: Data
                if consumed < count {
                    guard let data = try nextPacket(), (1...buffer.maximumPacketSize).contains(data.count) else {
                        throw AudioError.decodingFailed
                    }
                    packet = data
                    consumed += 1
                } else if !sentTail {
                    // Apple holds back a short tail at end of input. Feed the standard 20 ms
                    // silence packet used by PendantCoreTests and trim to the archive duration.
                    sentTail = true
                    packet = Data([0xf8, 0xff, 0xfe])
                } else {
                    return nil
                }
                guard let description = buffer.packetDescriptions else { throw AudioError.codecUnavailable }
                packet.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
                buffer.byteLength = UInt32(packet.count)
                buffer.packetCount = 1
                description.pointee = AudioStreamPacketDescription(
                    mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count)
                )
                status.pointee = .haveData
                return buffer
            } catch {
                failure = error
                return nil
            }
        }
    }
}
