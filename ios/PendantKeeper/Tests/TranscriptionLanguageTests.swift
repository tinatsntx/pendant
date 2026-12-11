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
            // BCP-47 extensions after a singleton are not regions (review round 2).
            (.spanish, "es-ES-u-ca-gregory", "es_ES"),
            (.spanish, "es-u-rg-mxzzzz", "es_US"),
            (.spanish, "es-MX-x-private", "es_MX"),
            (.spanish, "es-Latn-MX", "es_MX"),
            (.english, "en-u-ca-gregory-nu-latn", "en_US"),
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
        // Archive's speech section shows the default language's engine.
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
        XCTAssertTrue(engine.contains("try await Self(request, mayRequestAuthorization: false).automaticIssue()"))
        // Main's short-clip filter stays on Keeper's per-language queue.
        XCTAssertTrue(engine.contains("minimumDuration: { savedMinimumDuration() }, engineIssues: { ids in"))
        let queue = try source("PendantTranscripts/Sources/PendantTranscripts/AutoTranscriptionQueue.swift")
        XCTAssertTrue(queue.contains("let issues = try await engineIssues(work.map(\\.id))"))
    }

    func testTheRecordingScreenTranscribesWithItsOverride() throws {
        let detail = try source("PendantKeeper/App/RecordingsTab.swift")
        XCTAssertTrue(detail.contains("KeeperRecordingLanguagePicker(recordingID: recording.id, busy: speechBusy)"))
        // The picker is disabled while transcription or a model download runs (review round 1).
        XCTAssertTrue(detail.contains(".onPreferenceChange(SpeechWorkInProgressKey.self) { busy in MainActor.assumeIsolated { speechBusy = busy } }"))
        // Review round 2: a picker never stays disabled after the busy view unmounts mid-work.
        XCTAssertTrue(detail.contains(".onPreferenceChange(SpeechWorkInProgressKey.self) { busy in MainActor.assumeIsolated { speechBusy = busy } }\n"
                                      + "        // The button cancels its work when it leaves; it may unmount before reporting false.\n"
                                      + "        .onDisappear { speechBusy = false }"))
        let section = try source("PendantKeeper/App/TranscriptionLanguage.swift")
        XCTAssertTrue(section.contains(".onPreferenceChange(SpeechWorkInProgressKey.self) { busy in MainActor.assumeIsolated { downloading = busy } }\n"
                                       + "            // The status view cancels its download when it leaves; it may unmount before reporting false.\n"
                                       + "            .onDisappear { downloading = false }"))
        XCTAssertTrue(detail.contains("let language = KeeperTranscriptionLanguage.shared.choice(for: recording.id)"))
        XCTAssertTrue(detail.contains("transcriber: OnDeviceTranscriber(language.transcriptionLocale), store: store,"))
    }

    func testArchiveShowsTheChosenLanguagesEngine() throws {
        XCTAssertTrue(try source("PendantKeeper/App/KeeperViews.swift").contains("KeeperSpeechLanguageSection()"))
        let section = try source("PendantKeeper/App/TranscriptionLanguage.swift")
        XCTAssertTrue(section.contains("SpeechModelStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback)"))
        XCTAssertTrue(section.contains("OnDeviceRecognizerStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback)"))
    }

    /// Review round 2: changing a language, finishing a download or returning to Archive refreshes the
    /// queue, because a queue held only by blocked recordings asks for no charging wake on its own.
    func testLanguageAndEngineChangesRefreshTheQueue() throws {
        let section = try source("PendantKeeper/App/TranscriptionLanguage.swift")
        XCTAssertTrue(section.contains("func transcriptionEnginesChanged() { manualTranscriptSaved() }"))
        XCTAssertTrue(section.contains("model.setDefaultLanguage($0)\n                automation.transcriptionEnginesChanged()"))
        XCTAssertTrue(section.contains("model.setOverride($0, for: recordingID)\n            automation.transcriptionEnginesChanged()"))
        XCTAssertTrue(section.contains(".onChange(of: downloading) { _, busy in if !busy { automation.transcriptionEnginesChanged() } }"))
        let queue = try source("PendantTranscripts/Sources/PendantTranscripts/AutoTranscriptionQueue.swift")
        XCTAssertTrue(queue.contains("queuedCount > 0, servableCount.map({ $0 > 0 }) ?? true {"))
    }

    /// Codex review on 266f65b: while the only work waits on a temporarily unavailable recognizer, the
    /// queue's later start reaches the charging request, so the unattended retry is spaced (#36).
    func testABusyRecognizerRetrySpacesTheChargingRequest() throws {
        let adapter = try source("PendantKeeper/App/KeeperAutoTranscription.swift")
        XCTAssertTrue(adapter.contains("return try await chargingStart.needsCharging { try await queue.nextChargingRun() }"))
        XCTAssertTrue(adapter.contains("try requestCharging(chargingStart.earliest())"))
        XCTAssertEqual(adapter.components(separatedBy: "needsCharging: { try await needsCharging() }, request: { try requestChargingRun() }").count, 3)
        XCTAssertFalse(adapter.contains("queue.needsCharging()"))
        let automation = try source("PendantKeeper/App/KeeperAutomation.swift")
        XCTAssertTrue(automation.contains("func submitChargingRequest(earliest: Date?) throws {\n"
            + "        guard KeeperChargingStart.submits(queued: processingQueued, queuedEarliest: queuedEarliest, earliest: earliest) else { return }"))
        XCTAssertTrue(automation.contains("request.requiresNetworkConnectivity = false\n        request.earliestBeginDate = earliest"))
        XCTAssertTrue(automation.contains("processingQueued = true\n            queuedEarliest = earliest"))
        XCTAssertTrue(automation.contains("self.processingQueued = false\n                self.queuedEarliest = nil"))
        XCTAssertTrue(try source("PendantKeeper/App/PendantKeeperApp.swift")
            .contains("KeeperAutomation(requestCharging: services.submitChargingRequest(earliest:))"))
    }

    /// Codex review on 17d9f7a: on iOS 26 a model download this view did not start (another view, an earlier
    /// instance of it, or the system) ends with the status poll seeing `.installed`, while `downloading` never
    /// changes. That must re-arm the queue as this view's own download does, and only on that transition.
    func testAModelInstalledOutsideThisViewRefreshesTheQueue() throws {
        let section = try source("PendantKeeper/App/TranscriptionLanguage.swift")
        XCTAssertTrue(section.contains("SpeechModelStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback) {\n"
                                       + "                        automation.transcriptionEnginesChanged()\n"
                                       + "                    }"))
        let view = try source("PendantTranscripts/Sources/PendantTranscriptsUI/SpeechModelStatusView.swift")
        XCTAssertTrue(view.contains("if current.isNewlyInstalled(after: status) { onObservedInstall?() }\n"
                                    + "                status = current"))
    }

    /// Review round 3, bug 3: the foreground re-check lives on the app root, not on a lazily built List row
    /// that may be off-screen or on another tab when the owner returns from Settings.
    func testReturningToTheForegroundRechecksEnginesFromTheAppRoot() throws {
        let app = try source("PendantKeeper/App/PendantKeeperApp.swift")
        guard let phase = app.range(of: ".onChange(of: scenePhase) { _, next in"),
              let active = app.range(of: "if active {", range: phase.upperBound..<app.endIndex),
              let background = app.range(of: "} else if next == .background {", range: active.upperBound..<app.endIndex) else {
            return XCTFail("PendantKeeperApp lost its scene-phase handler")
        }
        XCTAssertTrue(app[active.upperBound..<background.lowerBound].contains("automation.transcriptionEnginesChanged()"))
        XCTAssertFalse(try source("PendantKeeper/App/TranscriptionLanguage.swift").contains(".onChange(of: scenePhase)"))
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
