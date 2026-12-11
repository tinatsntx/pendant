import Foundation
@testable import PendantTranscripts
import Testing

/// Owner check on a Mac, skipped unless `PENDANT_SPANISH_CLIP` names a synthetic (text-to-speech)
/// Spanish WAV. Never point it at a real recording (project rule 6). See the Keeper README's
/// "Transcription language" owner checks for how to make the clip with `say` and `afconvert`.
/// A command-line test runner has no speech-permission text, so on macOS 26 this exercises the
/// installed Spanish analyzer model; the legacy recognizer reports its permission reason instead.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PENDANT_SPANISH_CLIP"] != nil))
struct SyntheticSpanishClipTests {
    /// Keeper resolves a Spanish default and a Spanish per-recording override to the same strict
    /// request (`TranscriptionLanguageTests` in PendantKeeper); both are checked here by name.
    @Test(arguments: ["default", "override"])
    func syntheticSpanishClipTranscribesAsSpanish(route: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["PENDANT_SPANISH_CLIP"])
        let request = TranscriptionLocale(locale: Locale(identifier: "es_US"), allowsEnglishFallback: false)
        let result = try await OnDeviceTranscriber(request, mayRequestAuthorization: false).transcribe(
            audioURL: URL(fileURLWithPath: path), recordingID: "synthetic-spanish-\(route)",
            recordingStart: Date(timeIntervalSince1970: 1_800_000_000))
        guard case .transcribed(let transcript) = result else {
            Issue.record("Spanish was not transcribed via \(route): \(result)")
            return
        }
        #expect(Locale(identifier: transcript.localeIdentifier).language.languageCode?.identifier == "es")
        let words = transcript.segments.map(\.text).joined(separator: " ").lowercased()
        #expect(!words.isEmpty)
        let expected = (ProcessInfo.processInfo.environment["PENDANT_SPANISH_CLIP_WORD"] ?? "biblioteca").lowercased()
        #expect(words.contains(expected), "Transcript via \(route): \(words)")
    }
}
