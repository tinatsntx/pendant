import AVFoundation
import CoreMedia
import Foundation
import Speech

@available(iOS 26, macOS 26, *)
enum AnalyzerSpeech {
    static func installedLocale(for requested: Locale) async -> Locale? {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested),
              await AssetInventory.status(forModules: [module(for: locale)]) == .installed else { return nil }
        return locale
    }

    static func transcribe(
        _ file: sending AVAudioFile,
        locale: Locale,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscriptSegment]? {
        let transcriber = module(for: locale)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else { return nil }
        try Task.checkCancellation()
        let duration = Double(file.length) / file.processingFormat.sampleRate
        if duration == 0 { return [] }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: file.processingFormat
        ) else { throw AudioInputError.invalidAudioFormat }

        let reader = AnalyzerAudioInput(input: try AudioInput(file: file, format: format), progress: progress)
        let stream = AsyncThrowingStream<AnalyzerInput, any Error>(unfolding: { try await reader.next() })
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: .init(priority: .utility, modelRetention: .whileInUse))
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: [TranscriptSegment]?.self) { group in
                group.addTask {
                    var segments: [TranscriptSegment] = []
                    for try await result in transcriber.results where result.isFinal {
                        try Task.checkCancellation()
                        segments.append(contentsOf: passages(in: result, duration: duration))
                    }
                    return segments
                }
                group.addTask {
                    if let end = try await analyzer.analyzeSequence(stream) {
                        try await analyzer.finalizeAndFinish(through: end)
                    } else {
                        await analyzer.cancelAndFinishNow()
                    }
                    return nil
                }
                do {
                    var segments: [TranscriptSegment] = []
                    while let completed = try await group.next() {
                        if let completed { segments = completed }
                    }
                    try Task.checkCancellation()
                    return segments
                } catch {
                    group.cancelAll()
                    await analyzer.cancelAndFinishNow()
                    throw error
                }
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private static func module(for locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
    }

    private static func passages(in result: SpeechTranscriber.Result, duration: Double) -> [TranscriptSegment] {
        let text = result.text
        var timed: [TranscriptSegment] = []
        var leadingText = ""
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let range = run.audioTimeRange,
               let part = segment(leadingText + piece, range: range, confidence: run.transcriptionConfidence,
                                  duration: duration) {
                timed.append(part)
                leadingText = ""
            } else if let previous = timed.popLast() {
                timed.append(TranscriptSegment(
                    startOffset: previous.startOffset, endOffset: previous.endOffset,
                    text: previous.text + piece, confidence: previous.confidence
                ))
            } else {
                leadingText += piece
            }
        }
        if timed.isEmpty {
            return segment(String(text.characters), range: result.range, confidence: text.transcriptionConfidence,
                           duration: duration).map { [$0] } ?? []
        }
        return timed.passages(separator: "")
    }

    private static func segment(
        _ text: String, range: CMTimeRange, confidence: Double?, duration: Double
    ) -> TranscriptSegment? {
        guard range.start.seconds.isFinite, range.end.seconds.isFinite,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let start = min(duration, max(0, range.start.seconds))
        let end = min(duration, max(start, range.end.seconds))
        return TranscriptSegment(startOffset: start, endOffset: end, text: text, confidence: confidence)
    }
}

@available(iOS 26, macOS 26, *)
private actor AnalyzerAudioInput {
    private let input: AudioInput
    private let progress: @Sendable (Double) -> Void
    private var reported = 0.0

    init(input: sending AudioInput, progress: @escaping @Sendable (Double) -> Void) {
        self.input = input
        self.progress = progress
    }

    func next() throws -> AnalyzerInput? {
        guard let buffer = try input.next() else { return nil }
        let fraction = min(0.99, Double(input.file.framePosition) / Double(input.endFrame))
        if fraction - reported >= 0.005 {
            reported = fraction
            progress(fraction)
        }
        return AnalyzerInput(buffer: buffer)
    }
}
