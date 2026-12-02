import AVFoundation
import Foundation
import Speech

enum LegacySpeech {
    private static let window = 55.0
    private static let overlap = 2.0

    static func transcribe(
        _ file: AVAudioFile,
        recognizer: SFSpeechRecognizer,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscriptSegment] {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else {
            throw AudioInputError.invalidAudioFormat
        }
        let sampleRate = file.processingFormat.sampleRate
        let length = file.length
        let windowFrames = AVAudioFramePosition(window * sampleRate)
        let stepFrames = AVAudioFramePosition((window - overlap) * sampleRate)
        var start: AVAudioFramePosition = 0
        var stitched = ChunkStitcher()
        while start < length {
            try Task.checkCancellation()
            let end = min(length, start + windowFrames)
            let audio = try AudioInput(file: file, format: format, startFrame: start, endFrame: end)
            let duration = Double(end - start) / sampleRate
            let segments = try await recognize(audio, duration: duration, recognizer: recognizer)
            try Task.checkCancellation()
            stitched.append(segments, at: Double(start) / sampleRate, overlap: overlap)
            progress(min(0.99, Double(end) / Double(length)))
            if end == length { break }
            start += stepFrames
        }
        return stitched.segments.sorted { $0.startOffset < $1.startOffset }.passages(separator: " ")
    }

    private static func recognize(
        _ audio: AudioInput, duration: Double, recognizer: SFSpeechRecognizer
    ) async throws -> [TranscriptSegment] {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation

        let (results, continuation) = AsyncThrowingStream<[TranscriptSegment], any Error>.makeStream()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                continuation.yield(result.bestTranscription.segments.map {
                    let start = min(duration, max(0, $0.timestamp))
                    let end = min(duration, max(start, $0.timestamp + $0.duration))
                    return TranscriptSegment(
                        startOffset: start, endOffset: end, text: $0.substring,
                        confidence: $0.confidence > 0 ? Double($0.confidence) : nil
                    )
                })
                continuation.finish()
            } else if let error {
                let nsError = error as NSError
                // Speech reports a silent window as "No speech detected" on the legacy service.
                if nsError.domain == "kAFAssistantErrorDomain", nsError.code == 1110 {
                    continuation.yield([])
                    continuation.finish()
                } else {
                    continuation.finish(throwing: error)
                }
            }
        }
        defer {
            task.cancel()
            continuation.finish()
        }
        while let buffer = try audio.next() {
            request.append(buffer)
        }
        request.endAudio()

        return try await withThrowingTaskGroup(of: [TranscriptSegment].self) { group in
            group.addTask {
                for try await segments in results { return segments }
                try Task.checkCancellation()
                throw LegacySpeechError.noFinalResult
            }
            group.addTask {
                try await Task.sleep(for: .seconds(120))
                throw LegacySpeechError.timedOut
            }
            defer { group.cancelAll() }
            guard let segments = try await group.next() else { throw LegacySpeechError.noFinalResult }
            try Task.checkCancellation()
            return segments
        }
    }
}

private enum LegacySpeechError: LocalizedError {
    case noFinalResult
    case timedOut

    var errorDescription: String? {
        switch self {
        case .noFinalResult: "The on-device recognizer ended without a final result."
        case .timedOut: "The on-device recognizer did not finish this audio window."
        }
    }
}
