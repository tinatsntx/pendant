import AVFoundation
import Foundation
import Speech

public struct OnDeviceTranscriber: Transcriber {
    package let locale: Locale

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    package var fallbackAvailable: Bool {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return false }
        return recognizer.supportsOnDeviceRecognition && recognizer.isAvailable
    }

    public func transcribe(
        audioURL: URL,
        recordingID: String,
        recordingStart: Date,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        guard audioURL.isFileURL else { throw AudioInputError.invalidFileURL }

        let model: SpeechModelStatus
        if #available(iOS 26, macOS 26, *) {
            model = await SpeechAssetInstaller(locale: locale).status()
        } else {
            model = .unsupported
        }
        let legacy = SFSpeechRecognizer(locale: locale)
        guard let preferred = model.preferredEngine(legacyAvailable: legacy?.supportsOnDeviceRecognition == true) else {
            try Task.checkCancellation()
            return .unavailable(reason: "No installed on-device speech engine is available for \(locale.identifier).")
        }

        if let reason = try await authorizationIssue() {
            return .unavailable(reason: reason)
        }

        progress(0)
        let engine: Transcript.Engine
        let engineLocale: Locale
        let segments: [TranscriptSegment]
        if #available(iOS 26, macOS 26, *), case .analyzer(let analyzerLocale) = preferred,
           let result = try await AnalyzerSpeech.transcribe(
               open(audioURL), locale: analyzerLocale, progress: progress
           ) {
            engine = .speechAnalyzer
            engineLocale = analyzerLocale
            segments = result
        } else {
            try Task.checkCancellation()
            guard let legacy, legacy.supportsOnDeviceRecognition, legacy.isAvailable else {
                return .unavailable(reason: "On-device speech recognition is currently unavailable for \(locale.identifier).")
            }
            engine = .speechRecognizer
            engineLocale = legacy.locale
            segments = try await LegacySpeech.transcribe(open(audioURL), recognizer: legacy, progress: progress)
        }
        try Task.checkCancellation()
        progress(1)
        return .transcribed(Transcript(
            recordingID: recordingID,
            recordingStart: recordingStart,
            segments: segments,
            engine: engine,
            localeIdentifier: engineLocale.identifier
        ))
    }

    private func open(_ url: URL) throws -> AVAudioFile {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard rate.isFinite, rate >= 1, file.length >= 0 else {
            throw AudioInputError.invalidAudioFormat
        }
        return file
    }

    private func authorizationIssue() async throws -> String? {
        try Task.checkCancellation()
        guard let description = Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") as? String,
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "The app must provide a speech-recognition usage description."
        }
        let current = SFSpeechRecognizer.authorizationStatus()
        let status: SFSpeechRecognizerAuthorizationStatus
        if current == .notDetermined {
            status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        } else {
            status = current
        }
        try Task.checkCancellation()
        switch status {
        case .authorized: return nil
        case .denied: return "Speech recognition permission is off. Enable it in Settings to transcribe."
        case .restricted: return "Speech recognition is restricted on this device."
        case .notDetermined: return "Speech recognition permission has not been granted."
        @unknown default: return "Speech recognition permission is unavailable."
        }
    }
}
