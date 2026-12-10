import Foundation
@testable import PendantTranscripts
import Testing

@Test func legacyLocalesNormalizeAndOrderSupportedEquivalents() {
    let canada = Locale(identifier: "fr_CA")
    let france = Locale(identifier: "fr_FR")
    let english = Locale(identifier: "en_US")
    let locales: Set<Locale> = [france, english, canada]
    #expect(SpeechRecognitionRoute.legacyLocales(for: Locale(identifier: "fr-CA@calendar=iso8601"), supported: locales)
            == [canada, france, english])
    #expect(SpeechRecognitionRoute.legacyLocales(for: Locale(identifier: "fr_BE"), supported: locales)
            == [canada, france, english])
    #expect(SpeechRecognitionRoute.legacyLocales(for: Locale(identifier: "nl_NL"), supported: locales) == [english])
    #expect(SpeechRecognitionRoute.legacyLocales(for: english, supported: [france]).isEmpty)

    let traditional = Locale(identifier: "zh_Hant_TW")
    let simplified = Locale(identifier: "zh_Hans_CN")
    #expect(SpeechRecognitionRoute.legacyLocales(for: Locale(identifier: "zh_Hant_HK"), supported: [simplified, traditional])
            == [traditional, simplified])
}

@Test func chosenLanguageNeverAddsTheEnglishRecognizer() {
    let english = Locale(identifier: "en_US")
    let spain = Locale(identifier: "es_ES")
    let mexico = Locale(identifier: "es_MX")
    let unitedStates = Locale(identifier: "es_US")
    let locales: Set<Locale> = [english, spain, mexico, unitedStates]
    #expect(SpeechRecognitionRoute.legacyLocales(for: unitedStates, supported: locales, allowsEnglishFallback: false)
            == [unitedStates, mexico, spain])
    #expect(SpeechRecognitionRoute.legacyLocales(for: unitedStates, supported: [english], allowsEnglishFallback: false).isEmpty)
    // The system default keeps its long-standing fallback.
    #expect(SpeechRecognitionRoute.legacyLocales(for: unitedStates, supported: [english]) == [english])
    #expect(SpeechRecognitionRoute.legacyLocales(for: english, supported: locales, allowsEnglishFallback: false) == [english])
}

@Test func chosenLanguagePrefersRegionsOnTheSameContinent() {
    let spain = Locale(identifier: "es_ES")
    let mexico = Locale(identifier: "es_MX")
    let unitedStates = Locale(identifier: "es_US")
    // Identifier order alone would put es_ES first.
    #expect(SpeechRecognitionRoute.legacyLocales(for: mexico, supported: [spain, unitedStates], allowsEnglishFallback: false)
            == [unitedStates, spain])
    #expect(SpeechRecognitionRoute.legacyLocales(for: spain, supported: [mexico, unitedStates, spain], allowsEnglishFallback: false)
            == [spain, mexico, unitedStates])
    // The system default keeps identifier order for equal ranks.
    #expect(SpeechRecognitionRoute.legacyLocales(for: mexico, supported: [spain, unitedStates]) == [spain, unitedStates])
}

@Test func legacyCheckExplainsWhyTheRecognizerIsNotUsed() {
    let spanish = Locale(identifier: "es_US")
    let mexico = Locale(identifier: "es_MX")
    #expect(SpeechRecognitionRoute.legacyCheck(candidates: []) { _ in (onDevice: true, available: true) } == .languageUnsupported)
    #expect(SpeechRecognitionRoute.legacyCheck(candidates: [spanish, mexico]) { _ in (onDevice: false, available: true) } == .notOnDevice)
    #expect(SpeechRecognitionRoute.legacyCheck(candidates: [spanish, mexico]) { _ in nil } == .notOnDevice)
    #expect(SpeechRecognitionRoute.legacyCheck(candidates: [spanish, mexico]) { candidate in
        (onDevice: candidate == mexico, available: true)
    } == .ready(mexico))
    #expect(SpeechRecognitionRoute.legacyCheck(candidates: [spanish]) { _ in (onDevice: true, available: false) }
            == .temporarilyUnavailable(spanish))

    #expect(SpeechRecognitionRoute.reason(for: .ready(spanish), requested: spanish) == nil)
    for check in [SpeechRecognitionRoute.LegacyCheck.languageUnsupported, .notOnDevice, .temporarilyUnavailable(spanish)] {
        let reason = SpeechRecognitionRoute.reason(for: check, requested: spanish)
        #expect(reason?.contains("Spanish") == true)
        #expect(reason?.contains("English") == false)
    }
}

@Test func installedAnalyzerDoesNotConsultLegacyRecognitionOrItsPermission() async throws {
    let transcript = Transcript(recordingID: "test", recordingStart: Date(), segments: [],
                                engine: .speechAnalyzer, localeIdentifier: "en_US")
    let result = try await SpeechRecognitionRoute.transcribe(
        analyze: { transcript },
        legacyRecognizer: { () -> String? in Issue.record("Unexpected legacy lookup"); return nil },
        unavailableReason: "unavailable",
        authorizationIssue: { Issue.record("Unexpected permission check"); return "denied" }
    ) { _ in Issue.record("Unexpected legacy recognition"); return .unavailable(reason: "unavailable") }
    guard case .transcribed(let actual) = result else { Issue.record("Expected analyzer result"); return }
    #expect(actual == transcript)
}

@Test func missingAnalyzerRequiresLegacyAuthorizationBeforeRecognition() async throws {
    for denied in [true, false] {
        var calls: [String] = []
        let result = try await SpeechRecognitionRoute.transcribe(
            analyze: { nil },
            legacyRecognizer: { "fr_CA" },
            unavailableReason: "unavailable",
            authorizationIssue: {
                calls.append("authorize")
                return denied ? "denied" : nil
            }
        ) { locale in
            calls.append("recognize")
            return .transcribed(Transcript(recordingID: "legacy", recordingStart: Date(), segments: [],
                                           engine: .speechRecognizer, localeIdentifier: locale))
        }
        if denied {
            #expect(calls == ["authorize"])
            guard case .unavailable("denied") = result else { Issue.record("Expected denial"); return }
        } else {
            #expect(calls == ["authorize", "recognize"])
            guard case .transcribed(let transcript) = result else { Issue.record("Expected legacy result"); return }
            #expect(transcript.engine == .speechRecognizer)
            #expect(transcript.localeIdentifier == "fr_CA")
        }
    }
}

/// Codex review on 266f65b: only an installed recognizer that reports itself unavailable for now is
/// retried unattended. Anything that needs the owner (a missing recognizer, an unsupported language,
/// missing permission) is not.
@Test func onlyAnInstalledButBusyRecognizerIsRetriedUnattended() async throws {
    let spanish = Locale(identifier: "es_US")
    let missing = "No on-device Spanish speech engine is installed (es_US)."
    let permission = "Speech recognition permission is off. Enable it in Settings to transcribe."
    func issue(_ check: SpeechRecognitionRoute.LegacyCheck, permission denied: String? = nil) async throws -> RecordingEngineIssue? {
        try await SpeechRecognitionRoute.automaticIssue(legacy: check, requested: spanish, missingReason: missing,
                                                        authorizationIssue: { denied })
    }
    #expect(try await issue(.ready(spanish)) == nil)
    #expect(try await issue(.ready(spanish), permission: permission) == RecordingEngineIssue(reason: permission, retryLater: false))
    let busy = try #require(try await issue(.temporarilyUnavailable(spanish)))
    #expect(busy.retryLater)
    #expect(busy.reason == SpeechRecognitionRoute.reason(for: .temporarilyUnavailable(spanish), requested: spanish))
    // A busy recognizer without permission would never succeed unattended, so it isn't retried.
    #expect(try await issue(.temporarilyUnavailable(spanish), permission: permission)
        == RecordingEngineIssue(reason: permission, retryLater: false))
    #expect(try await issue(.notOnDevice) == RecordingEngineIssue(reason: missing, retryLater: false))
    #expect(try await issue(.languageUnsupported) == RecordingEngineIssue(reason: missing, retryLater: false))
}
