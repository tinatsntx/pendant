import AVFoundation
import Foundation
import Speech

/// The language one transcription asks for.
public struct TranscriptionLocale: Hashable, Sendable {
    public let locale: Locale
    /// True keeps the long-standing US English fallback for a locale without an engine. A language
    /// the owner chose sets false, so a Spanish recording never quietly becomes an English transcript.
    public let allowsEnglishFallback: Bool

    public init(locale: Locale, allowsEnglishFallback: Bool) {
        self.locale = locale
        self.allowsEnglishFallback = allowsEnglishFallback
    }
}

/// Whether the iOS 18–25 recognizer (`SFSpeechRecognizer`) can transcribe a language on this device.
public enum OnDeviceRecognizerStatus: Equatable, Sendable {
    case available(Locale)
    case unavailable(reason: String)
}

public struct OnDeviceTranscriber: Transcriber {
    package let locale: Locale
    package let allowsEnglishFallback: Bool
    private let mayRequestAuthorization: Bool

    public init(locale: Locale = .current, allowsEnglishFallback: Bool = true, mayRequestAuthorization: Bool = true) {
        self.locale = locale
        self.allowsEnglishFallback = allowsEnglishFallback
        self.mayRequestAuthorization = mayRequestAuthorization
    }

    public init(_ language: TranscriptionLocale, mayRequestAuthorization: Bool = true) {
        self.init(locale: language.locale, allowsEnglishFallback: language.allowsEnglishFallback,
                  mayRequestAuthorization: mayRequestAuthorization)
    }

    /// The background queue checks installed assets and existing permission before exporting audio.
    public static func automaticQueue(store: TranscriptStore, locale: Locale = .current) -> AutoTranscriptionQueue {
        automaticQueue(store: store) { _ in TranscriptionLocale(locale: locale, allowsEnglishFallback: true) }
    }

    /// `language` resolves each recording's language. Before any export, the queue checks every pending
    /// recording's own language (once per distinct language). A recording whose language has no
    /// installed engine is skipped with that reason, keeps its attempts and stays queued, so it is
    /// transcribed once the engine is installed; other recordings continue. The run reports an
    /// unavailable engine only when no pending recording can be served. An installed recognizer that
    /// reports itself unavailable for now is skipped the same way but keeps asking for charging wakes,
    /// spaced by `AutoTranscriptionQueue.temporaryRetryDelay`.
    public static func automaticQueue(
        store: TranscriptStore, language: @escaping @Sendable (_ recordingID: String?) -> TranscriptionLocale
    ) -> AutoTranscriptionQueue {
        AutoTranscriptionQueue(store: store, transcriber: RoutedTranscriber(language: language),
                               minimumDuration: { savedMinimumDuration() }, engineIssues: { ids in
            try await Self.blockedRecordings(ids, language: { language($0) }) { request in
                try await Self(request, mayRequestAuthorization: false).automaticIssue()
            }
        })
    }

    /// Short replies can carry a decision. Only skip them if the owner chose a cutoff.
    static func savedMinimumDuration() -> TimeInterval {
        let raw = UserDefaults.standard.object(forKey: AutoTranscriptionQueue.minimumDurationKey)
        if let value = raw as? Double { return max(0, value) }
        if let value = raw as? Int { return max(0, Double(value)) }
        return 0
    }

    /// A single explicit setup action, separate from the queue which must never prompt.
    public func prepareAutomaticSpeech() async throws -> String? {
        if #available(iOS 26, macOS 26, *), case .installed = await assetInstaller().status() { return nil }
        return try await authorizationIssue()
    }

    /// Checks each distinct language once; returns the issue for every ID whose language is unavailable.
    static func blockedRecordings<Issue>(
        _ ids: [String], language: (String) -> TranscriptionLocale,
        unavailableReason: (TranscriptionLocale) async throws -> Issue?
    ) async throws -> [String: Issue] {
        var checked: [TranscriptionLocale: Issue?] = [:]
        var blocked: [String: Issue] = [:]
        for id in ids {
            try Task.checkCancellation()
            let request = language(id)
            let reason: Issue?
            if let known = checked[request] {
                reason = known
            } else {
                reason = try await unavailableReason(request)
                try Task.checkCancellation()
                checked[request] = .some(reason)
            }
            if let reason { blocked[id] = reason }
        }
        return blocked
    }

    private func automaticIssue() async throws -> RecordingEngineIssue? {
        if #available(iOS 26, macOS 26, *), case .installed = await assetInstaller().status() { return nil }
        return try await SpeechRecognitionRoute.automaticIssue(
            legacy: legacyCheck(), requested: locale, missingReason: unavailableReason,
            authorizationIssue: { try await authorizationIssue() })
    }

    package var fallbackAvailable: Bool {
        legacyRecognizer()?.isAvailable == true
    }

    /// Reads only installed state and existing permission. It never prompts or downloads.
    public var onDeviceRecognizerStatus: OnDeviceRecognizerStatus {
        let check = legacyCheck()
        guard case .ready(let selected) = check else {
            return .unavailable(reason: SpeechRecognitionRoute.reason(for: check, requested: locale) ?? unavailableReason)
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .denied: return .unavailable(reason: "Speech recognition permission is off. Enable it in Settings to transcribe.")
        case .restricted: return .unavailable(reason: "Speech recognition is restricted on this device.")
        default: return .available(selected)
        }
    }

    @available(iOS 26, macOS 26, *)
    private func assetInstaller() -> SpeechAssetInstaller {
        SpeechAssetInstaller(locale: locale, allowsEnglishFallback: allowsEnglishFallback)
    }

    private var unavailableReason: String {
        let name = SpeechRecognitionRoute.languageName(locale)
        if #available(iOS 26, macOS 26, *) {
            return "No on-device \(name) speech engine is installed (\(locale.identifier)). Download Apple's \(name) speech model to transcribe."
        }
        return SpeechRecognitionRoute.reason(for: legacyCheck(), requested: locale)
            ?? "No installed on-device speech engine is available for \(locale.identifier)."
    }

    private func legacyCandidates() -> [Locale] {
        SpeechRecognitionRoute.legacyLocales(for: locale, supported: SFSpeechRecognizer.supportedLocales(),
                                             allowsEnglishFallback: allowsEnglishFallback)
    }

    private func legacyCheck() -> SpeechRecognitionRoute.LegacyCheck {
        SpeechRecognitionRoute.legacyCheck(candidates: legacyCandidates()) { candidate in
            SFSpeechRecognizer(locale: candidate).map { (onDevice: $0.supportsOnDeviceRecognition, available: $0.isAvailable) }
        }
    }

    private func legacyRecognizer() -> SFSpeechRecognizer? {
        for candidate in legacyCandidates() {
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
                let model = await assetInstaller().status()
                guard case .analyzer(let selected) = model.preferredEngine(legacyAvailable: false),
                      let segments = try await AnalyzerSpeech.transcribe(open(audioURL), locale: selected, progress: progress)
                else { return nil }
                return transcript(segments, engine: .speechAnalyzer, locale: selected)
            },
            legacyRecognizer: legacyRecognizer,
            unavailableReason: unavailableReason,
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

/// The automatic queue's engine: each recording's language is read when that recording is transcribed.
private struct RoutedTranscriber: Transcriber {
    let language: @Sendable (String?) -> TranscriptionLocale

    func transcribe(
        audioURL: URL,
        recordingID: String,
        recordingStart: Date,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> TranscriptionResult {
        try await OnDeviceTranscriber(language(recordingID), mayRequestAuthorization: false)
            .transcribe(audioURL: audioURL, recordingID: recordingID, recordingStart: recordingStart, progress: progress)
    }
}
