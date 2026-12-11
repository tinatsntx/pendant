import Foundation

enum SpeechRecognitionRoute {
    /// The analyzer can lose its assets between checking and starting. A nil result
    /// takes the same authorization path as a device with only the legacy engine.
    static func transcribe<Recognizer>(
        analyze: () async throws -> Transcript?,
        legacyRecognizer: () -> Recognizer?,
        unavailableReason: String,
        authorizationIssue: () async throws -> String?,
        recognize: (Recognizer) async throws -> TranscriptionResult
    ) async throws -> TranscriptionResult {
        try Task.checkCancellation()
        if let transcript = try await analyze() { return .transcribed(transcript) }
        try Task.checkCancellation()
        guard let recognizer = legacyRecognizer() else { return .unavailable(reason: unavailableReason) }
        if let reason = try await authorizationIssue() { return .unavailable(reason: reason) }
        try Task.checkCancellation()
        return try await recognize(recognizer)
    }

    /// Compare language identifiers without user preferences such as calendar or numbering
    /// system. Stable ordering matters because the Speech framework returns an unordered set.
    /// A language the owner chose sets `allowsEnglishFallback` to false, so a Spanish request
    /// never quietly runs the US English recognizer. For such a request, equally ranked regions on
    /// the requested region's continent come first (es_US prefers es_MX to es_ES); the system
    /// default keeps its identifier order.
    static func legacyLocales(for requested: Locale, supported: Set<Locale>,
                              allowsEnglishFallback: Bool = true) -> [Locale] {
        let wanted = requested.language
        let english = Locale(identifier: "en_US").language.maximalIdentifier
        let continent = allowsEnglishFallback ? nil : requested.region?.continent
        func distance(_ locale: Locale) -> Int {
            guard let continent else { return 0 }
            return locale.region?.continent == continent ? 0 : 1
        }
        func rank(_ locale: Locale) -> Int? {
            let language = locale.language
            if language.maximalIdentifier == wanted.maximalIdentifier { return 0 }
            if let code = wanted.languageCode, language.languageCode == code {
                return language.script == wanted.script ? 1 : 2
            }
            return allowsEnglishFallback && language.maximalIdentifier == english ? 3 : nil
        }
        return supported.compactMap { locale in rank(locale).map { (rank: $0, distance: distance(locale), locale: locale) } }
            .sorted { ($0.rank, $0.distance, $0.locale.identifier) < ($1.rank, $1.distance, $1.locale.identifier) }
            .map(\.locale)
    }

    /// What the legacy recognizer can do for one request, before any permission check.
    enum LegacyCheck: Equatable {
        /// The first candidate with an installed on-device recognizer that is ready now.
        case ready(Locale)
        /// An installed on-device recognizer exists but reports itself unavailable right now.
        case temporarilyUnavailable(Locale)
        /// The framework supports the language, but no candidate recognizes on this device.
        case notOnDevice
        /// No candidate locale at all, so the framework does not support the language here.
        case languageUnsupported
    }

    /// `probe` returns nil when no recognizer can be made for a locale.
    static func legacyCheck(candidates: [Locale],
                            probe: (Locale) -> (onDevice: Bool, available: Bool)?) -> LegacyCheck {
        guard !candidates.isEmpty else { return .languageUnsupported }
        for candidate in candidates {
            guard let state = probe(candidate), state.onDevice else { continue }
            return state.available ? .ready(candidate) : .temporarilyUnavailable(candidate)
        }
        return .notOnDevice
    }

    /// The automatic queue's issue when no installed analyzer serves a request, or nil when the legacy
    /// recognizer can. Only an installed recognizer that reports itself unavailable for now is worth
    /// retrying unattended. A missing recognizer, an unsupported language or missing permission needs
    /// the owner, so it asks for no charging wake.
    static func automaticIssue(legacy: LegacyCheck, requested: Locale, missingReason: String,
                               authorizationIssue: () async throws -> String?) async rethrows -> RecordingEngineIssue? {
        switch legacy {
        case .ready:
            return try await authorizationIssue().map { RecordingEngineIssue(reason: $0, retryLater: false) }
        case .temporarilyUnavailable:
            if let issue = try await authorizationIssue() { return RecordingEngineIssue(reason: issue, retryLater: false) }
            return RecordingEngineIssue(reason: reason(for: legacy, requested: requested) ?? missingReason, retryLater: true)
        case .notOnDevice, .languageUnsupported:
            return RecordingEngineIssue(reason: missingReason, retryLater: false)
        }
    }

    /// The reason shown when the legacy recognizer cannot be used, or nil when it can.
    static func reason(for check: LegacyCheck, requested: Locale) -> String? {
        let name = languageName(requested)
        switch check {
        case .ready:
            return nil
        case .temporarilyUnavailable(let locale):
            return "On-device \(name) speech recognition (\(locale.identifier)) is temporarily unavailable. Try again later."
        case .notOnDevice:
            return "This device supports \(name) speech recognition, but its on-device \(name) recognizer is not installed. "
                + "Adding \(name) as a dictation language in the system Settings may let the system download it."
        case .languageUnsupported:
            return "Speech recognition on this device does not support \(name)."
        }
    }

    /// The English name of a locale's language, such as "Spanish" for es_US.
    static func languageName(_ locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? locale.identifier
        return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? locale.identifier
    }
}
