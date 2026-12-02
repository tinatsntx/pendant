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
    static func legacyLocales(for requested: Locale, supported: Set<Locale>) -> [Locale] {
        let wanted = requested.language
        let english = Locale(identifier: "en_US").language.maximalIdentifier
        func rank(_ locale: Locale) -> Int? {
            let language = locale.language
            if language.maximalIdentifier == wanted.maximalIdentifier { return 0 }
            if let code = wanted.languageCode, language.languageCode == code {
                return language.script == wanted.script ? 1 : 2
            }
            return language.maximalIdentifier == english ? 3 : nil
        }
        return supported.compactMap { locale in rank(locale).map { (rank: $0, locale: locale) } }
            .sorted { ($0.rank, $0.locale.identifier) < ($1.rank, $1.locale.identifier) }
            .map(\.locale)
    }
}
