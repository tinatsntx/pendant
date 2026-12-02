import AVFoundation
import Foundation

enum AudioInputError: LocalizedError {
    case invalidFileURL
    case invalidAudioFormat
    case unreadableAudio

    var errorDescription: String? {
        switch self {
        case .invalidFileURL: "Select a local audio file."
        case .invalidAudioFormat: "The audio format could not be converted for speech recognition."
        case .unreadableAudio: "The audio file ended before its declared duration."
        }
    }
}

/// Pull-based conversion with bounded memory. Each window has its own converter state.
final class AudioInput {
    let file: AVAudioFile
    let startFrame: AVAudioFramePosition
    let endFrame: AVAudioFramePosition
    private let format: AVAudioFormat
    private let converter: AVAudioConverter?

    init(
        file: AVAudioFile,
        format: AVAudioFormat,
        startFrame: AVAudioFramePosition = 0,
        endFrame: AVAudioFramePosition? = nil
    ) throws {
        self.file = file
        self.format = format
        self.startFrame = startFrame
        self.endFrame = endFrame ?? file.length
        if file.processingFormat == format {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
                throw AudioInputError.invalidAudioFormat
            }
            self.converter = converter
        }
        file.framePosition = startFrame
    }

    func next() throws -> AVAudioPCMBuffer? {
        try Task.checkCancellation()
        guard let converter else { return try read(upTo: 4096) }
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw AudioInputError.invalidAudioFormat
        }
        let input = ConverterInput(reader: self)
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError, withInputFrom: input.buffer)
        if let error = input.error ?? conversionError { throw error }
        guard status != .error else { throw AudioInputError.invalidAudioFormat }
        return output.frameLength == 0 ? nil : output
    }

    private func read(upTo count: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        let frames = AudioReadBounds.frameCount(upTo: count, position: file.framePosition, end: endFrame)
        guard frames > 0 else { return nil }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw AudioInputError.invalidAudioFormat
        }
        try file.read(into: buffer, frameCount: frames)
        if buffer.frameLength > 0 { return buffer }
        let packetFrames = file.fileFormat.streamDescription.pointee.mFramesPerPacket
        guard AudioReadBounds.isAtFileEnd(position: file.framePosition, length: file.length, framesPerPacket: packetFrames)
        else { throw AudioInputError.unreadableAudio }
        return nil
    }

    // AVAudioConverter calls the input block synchronously during convert. The reader and
    // captured error are used only by that conversion and its owning task.
    private final class ConverterInput: @unchecked Sendable {
        let reader: AudioInput
        var error: (any Error)?

        init(reader: AudioInput) { self.reader = reader }

        func buffer(
            _ frames: AVAudioPacketCount,
            _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>
        ) -> AVAudioBuffer? {
            do {
                if let buffer = try reader.read(upTo: frames) {
                    status.pointee = .haveData
                    return buffer
                }
            } catch {
                self.error = error
            }
            status.pointee = .endOfStream
            return nil
        }
    }
}
