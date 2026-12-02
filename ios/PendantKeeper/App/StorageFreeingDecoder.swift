#if canImport(AVFoundation)
import AVFoundation
import AudioToolbox
import Foundation
import PendantCore

/// Validate each strict raw Opus frame independently at its native sample rate.
enum KeeperPageDecoder {
    static func verifies(_ page: FlashPage) -> Bool {
        guard page.classification == .audio, !page.frames.isEmpty else { return false }
        var asbd = AudioStreamBasicDescription(mSampleRate: 16_000, mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 320, mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &asbd),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: input, to: pcm),
              let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 640) else { return false }
        let source = Packet(format: input)
        for frame in page.frames {
            guard source.load(frame) else { return false }
            converter.reset()
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in source.pull(state) }
            guard error == nil, status == .haveData || status == .inputRanDry, !source.ready,
                  output.frameLength == 320 else { return false }
        }
        return true
    }

    private final class Packet: @unchecked Sendable {
        let buffer: AVAudioCompressedBuffer
        var ready = false
        init(format: AVAudioFormat) {
            buffer = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: 1_275)
        }

        func load(_ data: Data) -> Bool {
            guard (1...buffer.maximumPacketSize).contains(data.count), let info = buffer.packetDescriptions else { return false }
            data.copyBytes(to: buffer.data.assumingMemoryBound(to: UInt8.self), count: data.count)
            buffer.byteLength = UInt32(data.count)
            buffer.packetCount = 1
            info.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(data.count))
            ready = true
            return true
        }

        func pull(_ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioCompressedBuffer? {
            guard ready else { state.pointee = .noDataNow; return nil }
            ready = false
            state.pointee = .haveData
            return buffer
        }
    }
}
#endif
