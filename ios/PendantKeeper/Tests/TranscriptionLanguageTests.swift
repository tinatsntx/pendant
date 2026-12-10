import Foundation
import XCTest
@testable import PendantKeeper

/// Phase 1: a transcription language default (System / English / Spanish) and a per-recording override
/// (English / Spanish), resolved when a recording is transcribed. Synthetic recording IDs only.
final class TranscriptionLanguageTests: XCTestCase {
    private let recording = "synthetic-recording-a"
    private let other = "synthetic-recording-b"

    private func settingsFile() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keeper-language-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appending(path: "Keeper settings/transcription-language.json")
    }

    // MARK: Resolution

    func testTheSystemDefaultKeepsTodaysBehaviour() {
        let choice = TranscriptionLanguageResolver.choice(defaultLanguage: .system, override: nil, systemLocaleIdentifier: "fr_FR")
        XCTAssertEqual(choice, TranscriptionLanguageChoice(localeIdentifier: "fr_FR", allowsEnglishFallback: true))
    }

    func testASpanishDefaultAsksForSpanishWithoutTheEnglishFallback() {
        let choice = TranscriptionLanguageResolver.choice(defaultLanguage: .spanish, override: nil, systemLocaleIdentifier: "en_US")
        XCTAssertEqual(choice, TranscriptionLanguageChoice(localeIdentifier: "es_US", allowsEnglishFallback: false))
    }

    func testASpanishOverrideWinsOverAnEnglishDefault() {
        let choice = TranscriptionLanguageResolver.choice(defaultLanguage: .english, override: .spanish, systemLocaleIdentifier: "en_US")
        XCTAssertEqual(choice, TranscriptionLanguageChoice(localeIdentifier: "es_US", allowsEnglishFallback: false))
        let english = TranscriptionLanguageResolver.choice(defaultLanguage: .spanish, override: .english, systemLocaleIdentifier: "en_US")
        XCTAssertEqual(english, TranscriptionLanguageChoice(localeIdentifier: "en_US", allowsEnglishFallback: false))
    }

    func testAnOverrideAppliesEvenWhenTheDefaultIsSystem() {
        let choice = TranscriptionLanguageResolver.choice(defaultLanguage: .system, override: .spanish, systemLocaleIdentifier: "en_US")
        XCTAssertEqual(choice, TranscriptionLanguageChoice(localeIdentifier: "es_US", allowsEnglishFallback: false))
    }

    func testTheIPhoneRegionIsKeptOnlyForItsOwnLanguage() {
        let cases: [(TranscriptionLanguage, String, String)] = [
            (.spanish, "es_MX", "es_MX"),
            (.spanish, "es-MX@calendar=gregorian", "es_MX"),
            (.spanish, "es_419", "es_419"),
            (.spanish, "es", "es_US"),
            (.spanish, "en_GB", "es_US"),
            (.english, "en-GB", "en_GB"),
            (.english, "en_US@rg=gbzzzz", "en_US"),
            (.english, "es_MX", "en_US"),
            (.english, "", "en_US"),
        ]
        for (language, system, expected) in cases {
            XCTAssertEqual(TranscriptionLanguageResolver.localeIdentifier(for: language, systemLocaleIdentifier: system), expected,
                           "\(language) on \(system)")
        }
    }

    // MARK: Settings file

    func testANewInstallUsesTheSystemDefaultWithNoOverrides() throws {
        let settings = TranscriptionLanguageSettings(file: try settingsFile())
        XCTAssertEqual(settings.defaultLanguage, .system)
        XCTAssertNil(settings.override(for: recording))
        XCTAssertEqual(settings.choice(for: nil, systemLocaleIdentifier: "en_US"),
                       TranscriptionLanguageChoice(localeIdentifier: "en_US", allowsEnglishFallback: true))
    }

    func testTheDefaultAndOverridesSurviveARelaunch() throws {
        let file = try settingsFile()
        let first = TranscriptionLanguageSettings(file: file)
        try first.setDefaultLanguage(.spanish)
        try first.setOverride(.english, for: recording)

        let relaunched = TranscriptionLanguageSettings(file: file)
        XCTAssertEqual(relaunched.defaultLanguage, .spanish)
        XCTAssertEqual(relaunched.override(for: recording), .english)
        XCTAssertNil(relaunched.override(for: other))
        XCTAssertEqual(relaunched.choice(for: recording, systemLocaleIdentifier: "en_US").localeIdentifier, "en_US")
        XCTAssertEqual(relaunched.choice(for: other, systemLocaleIdentifier: "en_US").localeIdentifier, "es_US")
        // The automatic queue's pre-export check asks for the default.
        XCTAssertEqual(relaunched.choice(for: nil, systemLocaleIdentifier: "en_US").localeIdentifier, "es_US")
    }

    func testClearingAnOverrideReturnsTheRecordingToTheDefault() throws {
        let file = try settingsFile()
        let settings = TranscriptionLanguageSettings(file: file)
        try settings.setDefaultLanguage(.english)
        try settings.setOverride(.spanish, for: recording)
        XCTAssertEqual(settings.choice(for: recording, systemLocaleIdentifier: "en_US").localeIdentifier, "es_US")
        try settings.setOverride(nil, for: recording)
        XCTAssertNil(TranscriptionLanguageSettings(file: file).override(for: recording))
        XCTAssertEqual(settings.choice(for: recording, systemLocaleIdentifier: "en_US").localeIdentifier, "en_US")
    }

    func testADamagedFileReadsAsTheSystemDefaultAndIsReplacedOnTheNextChoice() throws {
        let file = try settingsFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: file)
        let settings = TranscriptionLanguageSettings(file: file)
        XCTAssertEqual(settings.defaultLanguage, .system)
        try settings.setDefaultLanguage(.spanish)
        XCTAssertEqual(TranscriptionLanguageSettings(file: file).defaultLanguage, .spanish)
    }

    func testUnknownLanguagesFromALaterVersionAreIgnored() throws {
        let file = try settingsFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let json = #"{"version":2,"defaultLanguage":"french","overrides":{"synthetic-recording-a":"german","synthetic-recording-b":"spanish"}}"#
        try Data(json.utf8).write(to: file)
        let settings = TranscriptionLanguageSettings(file: file)
        XCTAssertEqual(settings.defaultLanguage, .system)
        XCTAssertNil(settings.override(for: recording))
        XCTAssertEqual(settings.override(for: other), .spanish)
    }

    func testAFailedSaveKeepsTheEarlierChoice() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "keeper-language-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A regular file where the settings folder should be makes every write fail.
        let blocker = directory.appending(path: "Keeper settings")
        try Data([1]).write(to: blocker)
        let settings = TranscriptionLanguageSettings(file: blocker.appending(path: "transcription-language.json"))
        XCTAssertThrowsError(try settings.setDefaultLanguage(.spanish))
        XCTAssertThrowsError(try settings.setOverride(.spanish, for: recording))
        XCTAssertEqual(settings.defaultLanguage, .system)
        XCTAssertNil(settings.override(for: recording))
    }

    // MARK: Wiring (source checks; the iOS-only views and adapters do not build on Linux)

    private func source(_ path: String) throws -> String {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
    }

    func testTheAutomaticQueueResolvesEachRecordingsLanguageWhenItIsTranscribed() throws {
        let adapter = try source("PendantKeeper/App/KeeperAutoTranscription.swift")
        XCTAssertTrue(adapter.contains("OnDeviceTranscriber.automaticQueue(store: store) { TranscriptionLanguageSettings.shared.transcriptionLocale(for: $0) }"))
        let engine = try source("PendantTranscripts/Sources/PendantTranscripts/OnDeviceTranscriber.swift")
        XCTAssertTrue(engine.contains("try await OnDeviceTranscriber(language(recordingID), mayRequestAuthorization: false)"))
        // Every pending recording's own language is checked before any export.
        XCTAssertTrue(engine.contains("try await Self.blockedRecordings(ids, language: { language($0) }) { request in"))
        XCTAssertTrue(engine.contains("try await Self(request, mayRequestAuthorization: false).automaticUnavailableReason()"))
        let queue = try source("PendantTranscripts/Sources/PendantTranscripts/AutoTranscriptionQueue.swift")
        XCTAssertTrue(queue.contains("let blocked = try await blockedRecordings(work.map(\\.id))"))
    }

    func testTheRecordingScreenTranscribesWithItsOverride() throws {
        let detail = try source("PendantKeeper/App/RecordingsTab.swift")
        XCTAssertTrue(detail.contains("KeeperRecordingLanguagePicker(recordingID: recording.id, busy: speechBusy)"))
        // The picker is disabled while transcription or a model download runs (review round 1).
        XCTAssertTrue(detail.contains(".onPreferenceChange(SpeechWorkInProgressKey.self) { busy in MainActor.assumeIsolated { speechBusy = busy } }"))
        XCTAssertTrue(detail.contains("let language = KeeperTranscriptionLanguage.shared.choice(for: recording.id)"))
        XCTAssertTrue(detail.contains("transcriber: OnDeviceTranscriber(language.transcriptionLocale), store: store,"))
    }

    func testArchiveShowsTheChosenLanguagesEngine() throws {
        XCTAssertTrue(try source("PendantKeeper/App/KeeperViews.swift").contains("KeeperSpeechLanguageSection()"))
        let section = try source("PendantKeeper/App/TranscriptionLanguage.swift")
        XCTAssertTrue(section.contains("SpeechModelStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback)"))
        XCTAssertTrue(section.contains("OnDeviceRecognizerStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback)"))
    }

    func testAChosenLanguageNeverFallsBackToEnglishInTheEngines() throws {
        let installer = try source("PendantTranscripts/Sources/PendantTranscripts/SpeechAssetInstaller.swift")
        guard let strict = installer.range(of: "guard allowsEnglishFallback else { return Self.sameLanguage(status, as: locale) }"),
              let fallback = installer.range(of: "let english = Locale(identifier: \"en_US\")") else {
            return XCTFail("SpeechAssetInstaller.status() lost its chosen-language guard")
        }
        XCTAssertLessThan(strict.lowerBound, fallback.lowerBound)
        let route = try source("PendantTranscripts/Sources/PendantTranscripts/SpeechRecognitionRoute.swift")
        XCTAssertTrue(route.contains("return allowsEnglishFallback && language.maximalIdentifier == english ? 3 : nil"))
    }
}
