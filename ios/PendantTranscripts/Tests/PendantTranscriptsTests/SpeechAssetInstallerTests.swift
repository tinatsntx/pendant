import Foundation
@testable import PendantTranscripts
import Testing

@Suite struct SpeechAssetInstallerTests {
    private let english = Locale(identifier: "en_US")
    private let french = Locale(identifier: "fr_FR")
    private let spanish = Locale(identifier: "es_US")

    @Test func checksDoNotRequestAnInstallation() async {
        let inventory = FakeSpeechInventory([french: .supported(french), english: .installed(english)])
        let installer = SpeechAssetInstaller(locale: french, inventory: inventory)
        let status = await installer.status()
        #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
        #expect(status.downloadLocale == french)
        #else
        #expect(status.downloadLocale == nil)
        #endif
        #expect(status.preferredEngine(legacyAvailable: true) == .recognizer)
        #expect(status.preferredEngine(legacyAvailable: false) == nil)
        #expect(await inventory.requests.isEmpty)
    }

    @Test func unsupportedLocaleFallsBackToEnglish() async {
        let inventory = FakeSpeechInventory([english: .installed(english)])
        let status = await SpeechAssetInstaller(locale: french, inventory: inventory).status()
        #expect(status == .installed(english))
        #expect(status.downloadLocale == nil)
        #expect(status.preferredEngine(legacyAvailable: false) == .analyzer(english))
        #expect(await inventory.requests.isEmpty)
    }

    @Test func chosenLanguageNeverFallsBackToEnglish() async {
        let inventory = FakeSpeechInventory([english: .installed(english)])
        let installer = SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: inventory)
        let status = await installer.status()
        #expect(status == .unsupported)
        #expect(status.downloadLocale == nil)
        #expect(status.preferredEngine(legacyAvailable: false) == nil)
        #expect(await inventory.requests.isEmpty)
    }

    @Test func chosenSpanishShowsTheSpanishModelWhileEnglishIsInstalled() async {
        let inventory = FakeSpeechInventory([spanish: .supported(spanish), english: .installed(english)])
        let status = await SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: inventory).status()
        #expect(status == .supported(spanish))
        #expect(status.locale == spanish)
        #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
        #expect(status.downloadLocale == spanish)
        #endif
        #expect(status.preferredEngine(legacyAvailable: false) == nil)
        #expect(await inventory.requests.isEmpty)
    }

    @Test func chosenLanguageAcceptsAnotherRegionButNotAnotherLanguage() async {
        let mexico = Locale(identifier: "es_MX")
        let regional = FakeSpeechInventory([spanish: .installed(mexico)])
        let installed = await SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: regional).status()
        #expect(installed.preferredEngine(legacyAvailable: false) == .analyzer(mexico))

        let wrong = FakeSpeechInventory([spanish: .installed(english)])
        #expect(await SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: wrong).status() == .unsupported)
    }

    @Test func existingSystemDownloadCanBeObservedWithoutRequestingIt() async {
        let inventory = FakeSpeechInventory([english: .downloading(english)])
        let status = await SpeechAssetInstaller(locale: english, inventory: inventory).status()
        #expect(status == .downloading(english))
        #expect(status.downloadLocale == nil)
        #expect(status.preferredEngine(legacyAvailable: true) == .recognizer)
        #expect(await inventory.requests.isEmpty)
    }

    #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
    @Test func alreadyInstalledDoesNotRequestAnotherDownload() async throws {
        let inventory = FakeSpeechInventory([english: .installed(english)])
        let installer = SpeechAssetInstaller(locale: english, inventory: inventory)
        try await installer.install { _ in Issue.record("Unexpected progress for an installed model") }
        #expect(await installer.status().downloadLocale == nil)
        #expect(await inventory.requests.isEmpty)
    }

    @Test func successfulInstallReportsProgressAndChangesTheNextEngineSelection() async throws {
        let inventory = FakeSpeechInventory([english: .supported(english)])
        let installer = SpeechAssetInstaller(locale: french, inventory: inventory)
        #expect(await installer.status().preferredEngine(legacyAvailable: true) == .recognizer)
        let (progress, signal) = AsyncStream<Double>.makeStream()
        try await installer.install { signal.yield($0.fractionCompleted) }
        signal.finish()
        var values: [Double] = []
        for await fraction in progress { values.append(fraction) }
        #expect(values == [0.5])
        #expect(await inventory.requests == [english])
        let final = await installer.status()
        #expect(final.downloadLocale == nil)
        #expect(final.preferredEngine(legacyAvailable: true) == .analyzer(english))
    }

    @Test func modelInstalledBetweenCheckAndRequestIsAccepted() async throws {
        let inventory = FakeSpeechInventory([english: .supported(english)], behavior: .installedElsewhere)
        let installer = SpeechAssetInstaller(locale: english, inventory: inventory)
        try await installer.install { _ in Issue.record("Already installed by the system") }
        #expect(await installer.status().preferredEngine(legacyAvailable: true) == .analyzer(english))
    }

    @Test func failedOrIncompleteInstallationKeepsTheFallbackAndRetry() async {
        for behavior in [FakeSpeechInventory.Behavior.fail, .incomplete] {
            let inventory = FakeSpeechInventory([english: .supported(english)], behavior: behavior)
            let installer = SpeechAssetInstaller(locale: english, inventory: inventory)
            do {
                try await installer.install { _ in }
                Issue.record("Expected installation to fail")
            } catch {
                let expected = behavior == .fail ? "Speech model download failed. Synthetic error."
                    : "The speech model is not installed yet. Check its status and try again."
                #expect(error.localizedDescription == expected)
            }
            let status = await installer.status()
            #expect(status.downloadLocale == english)
            #expect(status.preferredEngine(legacyAvailable: true) == .recognizer)
            #expect(await inventory.requests == [english])
        }
    }

    @Test func cancellationKeepsTheFallbackAndRetry() async {
        let inventory = FakeSpeechInventory([english: .supported(english)], behavior: .waitForCancellation)
        let installer = SpeechAssetInstaller(locale: english, inventory: inventory)
        let (started, signal) = AsyncStream<Progress>.makeStream()
        let task = Task { try await installer.install { signal.yield($0) } }
        var iterator = started.makeAsyncIterator()
        let download = await iterator.next()
        signal.finish()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(download?.isCancelled == true)
        let status = await installer.status()
        #expect(status.downloadLocale == english)
        #expect(status.preferredEngine(legacyAvailable: true) == .recognizer)
        #expect(await inventory.requests == [english])
    }

    @Test func chosenSpanishDownloadRequestsOnlyTheSpanishModel() async throws {
        let inventory = FakeSpeechInventory([spanish: .supported(spanish), english: .supported(english)])
        let installer = SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: inventory)
        try await installer.install { _ in }
        #expect(await inventory.requests == [spanish])
        #expect(await installer.status() == .installed(spanish))
    }

    @Test func chosenLanguageOfferNeverInstallsAnotherLanguage() async {
        // The system maps the Spanish offer to English, or a caller offers English to a Spanish installer.
        for (models, offer) in [([spanish: SpeechModelStatus.supported(english)], spanish),
                                ([english: SpeechModelStatus.supported(english)], english)] {
            let inventory = FakeSpeechInventory(models)
            let installer = SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: inventory)
            do {
                try await installer.install(for: offer) { _ in Issue.record("Unexpected progress") }
                Issue.record("Expected an unsupported model")
            } catch {
                #expect(error.localizedDescription == "This device does not support the requested speech model.")
            }
            #expect(await inventory.requests.isEmpty)
        }
    }

    @Test func chosenLanguageWithoutAModelDoesNotInstallEnglish() async {
        let inventory = FakeSpeechInventory([english: .supported(english)])
        let installer = SpeechAssetInstaller(locale: spanish, allowsEnglishFallback: false, inventory: inventory)
        await #expect(throws: SpeechModelInstallError.self) { try await installer.install { _ in } }
        #expect(await inventory.requests.isEmpty)
    }

    @Test func unavailableOfferDoesNotInstallADifferentLanguage() async {
        let inventory = FakeSpeechInventory([english: .supported(english)])
        let installer = SpeechAssetInstaller(locale: french, inventory: inventory)
        await #expect(throws: SpeechModelInstallError.self) {
            try await installer.install(for: french) { _ in }
        }
        #expect(await inventory.requests.isEmpty)
    }
    #endif
}

private actor FakeSpeechInventory: SpeechAssetInventory {
    enum Behavior { case succeed, installedElsewhere, fail, incomplete, waitForCancellation }
    private var models: [Locale: SpeechModelStatus]
    private let behavior: Behavior
    private(set) var requests: [Locale] = []

    init(_ models: [Locale: SpeechModelStatus], behavior: Behavior = .succeed) {
        self.models = models
        self.behavior = behavior
    }

    func status(for locale: Locale) -> SpeechModelStatus { models[locale] ?? .unsupported }

    #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
    func request(for locale: Locale) -> SpeechAssetDownload? {
        requests.append(locale)
        if behavior == .installedElsewhere {
            models[locale] = .installed(locale)
            return nil
        }
        let download = Progress(totalUnitCount: 2)
        download.completedUnitCount = 1
        return SpeechAssetDownload(progress: download) { try await self.finish(for: locale) }
    }

    private func finish(for locale: Locale) async throws {
        switch behavior {
        case .succeed, .installedElsewhere: models[locale] = .installed(locale)
        case .incomplete: break
        case .fail: throw SyntheticError()
        case .waitForCancellation: try await Task.sleep(for: .seconds(30))
        }
    }

    private struct SyntheticError: LocalizedError {
        var errorDescription: String? { "Synthetic error." }
    }
    #endif
}

/// Codex review on 17d9f7a: the Archive view re-arms automatic transcription when its status check sees the
/// model become installed by a download it did not run. Only that transition counts: not a first look at an
/// installed model, and not a check after this view's own download already showed `.installed`.
@Test func aModelIsNewlyInstalledOnlyWhenAWatchedDownloadFinishes() {
    let spanish = Locale(identifier: "es_US")
    let installed = SpeechModelStatus.installed(spanish)
    #expect(installed.isNewlyInstalled(after: .downloading(spanish)))
    #expect(installed.isNewlyInstalled(after: .supported(spanish)))
    #expect(!installed.isNewlyInstalled(after: nil))
    #expect(!installed.isNewlyInstalled(after: installed))
    #expect(!SpeechModelStatus.downloading(spanish).isNewlyInstalled(after: .supported(spanish)))
    #expect(!SpeechModelStatus.supported(spanish).isNewlyInstalled(after: installed))
}
