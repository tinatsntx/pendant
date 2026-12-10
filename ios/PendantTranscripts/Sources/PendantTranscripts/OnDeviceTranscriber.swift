import AVFoundation
import Foundation
import Speech

public struct OnDeviceTranscriber: Transcriber {
    package let locale: Locale
    private let mayRequestAuthorization: Bool

    public init(locale: Locale = .current, mayRequestAuthorization: Bool = true) {
        self.locale = locale
        self.mayRequestAuthorization = mayRequestAuthorization
    }

    /// The background queue checks installed assets and existing permission before exporting audio.
    public static func automaticQueue(store: TranscriptStore, locale: Locale = .current) -> AutoTranscriptionQueue {
        let engine = Self(locale: locale, mayRequestAuthorization: false)
        return AutoTranscriptionQueue(
            store: store,
            transcriber: engine,
            minimumDuration: {
                let raw = UserDefaults.standard.object(forKey: AutoTranscriptionQueue.minimumDurationKey)
                if let value = raw as? Double { return max(0, value) }
                if let value = raw as? Int { return max(0, Double(value)) }
                return 3
            }
        ) {
            if #available(iOS 26, macOS 26, *),
               case .installed = await SpeechAssetInstaller(locale: locale).status() { return nil }
            guard engine.fallbackAvailable else {
                return "No installed on-device speech engine is available for \(locale.identifier)."
            }
            return try await engine.authorizationIssue()
        }
    }

    package var fallbackAvailable: Bool {
        legacyRecognizer()?.isAvailable == true
    }

    private func legacyRecognizer() -> SFSpeechRecognizer? {
        let candidates = SpeechRecognitionRoute.legacyLocales(for: locale, supported: SFSpeechRecognizer.supportedLocales())
        for candidate in candidates {
            if let recognizer = SFSpeechRecognizer(locale: candidate), recognizer.supportsOnDeviceRecognition {
                return recognizer
            }
        }
        return nil
    }

    public func transcribe(
        audioURL: URL,
        recordingID: String,
        recordingStart: Date,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        guard audioURL.isFileURL else { throw AudioInputError.invalidFileURL }

        func transcript(_ segments: [TranscriptSegment], engine: Transcript.Engine, locale: Locale) -> Transcript {
            Transcript(recordingID: recordingID, recordingStart: recordingStart, segments: segments,
                       engine: engine, localeIdentifier: locale.identifier)
        }

        progress(0)
        let result = try await SpeechRecognitionRoute.transcribe(
            analyze: {
                guard #available(iOS 26, macOS 26, *) else { return nil }
                let model = await SpeechAssetInstaller(locale: locale).status()
                guard case .analyzer(let selected) = model.preferredEngine(legacyAvailable: false),
                      let segments = try await AnalyzerSpeech.transcribe(open(audioURL), locale: selected, progress: progress)
                else { return nil }
                return transcript(segments, engine: .speechAnalyzer, locale: selected)
            },
            legacyRecognizer: legacyRecognizer,
            unavailableReason: "No installed on-device speech engine is available for \(locale.identifier).",
            authorizationIssue: authorizationIssue
        ) { recognizer in
            guard recognizer.isAvailable else {
                return .unavailable(reason: "On-device speech recognition is currently unavailable for \(recognizer.locale.identifier).")
            }
            let segments = try await LegacySpeech.transcribe(open(audioURL), recognizer: recognizer, progress: progress)
            return .transcribed(transcript(segments, engine: .speechRecognizer, locale: recognizer.locale))
        }
        try Task.checkCancellation()
        if case .transcribed = result { progress(1) }
        return result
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
        if current == .notDetermined && mayRequestAuthorization {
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
