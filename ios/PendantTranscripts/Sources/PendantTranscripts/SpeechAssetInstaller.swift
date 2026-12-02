import Foundation
#if canImport(Speech)
import Speech
#endif

public enum SpeechModelStatus: Equatable, Sendable {
    case unsupported
    case supported(Locale)
    case downloading(Locale)
    case installed(Locale)

    public var downloadLocale: Locale? {
        #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
        if case .supported(let locale) = self { return locale }
        #endif
        return nil
    }

    package enum Engine: Equatable {
        case analyzer(Locale)
        case recognizer
    }

    package func preferredEngine(legacyAvailable: Bool) -> Engine? {
        if case .installed(let locale) = self { return .analyzer(locale) }
        return legacyAvailable ? .recognizer : nil
    }
}

protocol SpeechAssetInventory: Sendable {
    func status(for locale: Locale) async -> SpeechModelStatus
    #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
    func request(for locale: Locale) async throws -> SpeechAssetDownload?
    #endif
}

#if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
struct SpeechAssetDownload: Sendable {
    let progress: Progress
    let run: @Sendable () async throws -> Void
}
#endif

public struct SpeechAssetInstaller: Sendable {
    private let inventory: any SpeechAssetInventory
    private let locale: Locale

    init(locale: Locale, inventory: any SpeechAssetInventory) {
        self.locale = locale
        self.inventory = inventory
    }

    #if canImport(Speech)
    @available(iOS 26, macOS 26, *)
    public init(locale: Locale = .current) {
        self.init(locale: locale, inventory: AppleSpeechAssetInventory())
    }
    #endif

    public func status() async -> SpeechModelStatus {
        let status = await inventory.status(for: locale)
        let english = Locale(identifier: "en_US")
        if status == .unsupported, locale != english {
            return await inventory.status(for: english)
        }
        return status
    }

    #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
    /// Call only from an explicit download action. The progress belongs to the system request.
    public func install(progress: @MainActor @Sendable (Progress) -> Void) async throws {
        try await install(for: nil, progress: progress)
    }

    package func install(
        for offeredLocale: Locale?, progress: @MainActor @Sendable (Progress) -> Void
    ) async throws {
        try Task.checkCancellation()
        // Pin a button's offer to the language the user saw, even if device capabilities changed.
        let current = if let offeredLocale { await inventory.status(for: offeredLocale) } else { await status() }
        try Task.checkCancellation()
        switch current {
        case .installed:
            return
        case .unsupported:
            throw SpeechModelInstallError.unsupported
        case .supported(let assetLocale), .downloading(let assetLocale):
            do {
                if let download = try await inventory.request(for: assetLocale) {
                    try await withTaskCancellationHandler {
                        await progress(download.progress)
                        try Task.checkCancellation()
                        try await download.run()
                    } onCancel: {
                        download.progress.cancel()
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw SpeechModelInstallError.failed(error.localizedDescription)
            }
            let final = await inventory.status(for: assetLocale)
            try Task.checkCancellation()
            guard case .installed = final else { throw SpeechModelInstallError.incomplete }
        }
    }
    #endif
}

#if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
enum SpeechModelInstallError: LocalizedError {
    case unsupported
    case incomplete
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: "This device does not support the requested speech model."
        case .incomplete: "The speech model is not installed yet. Check its status and try again."
        case .failed(let reason): "Speech model download failed. \(reason)"
        }
    }
}
#endif

#if canImport(Speech)
@available(iOS 26, macOS 26, *)
private struct AppleSpeechAssetInventory: SpeechAssetInventory {
    func status(for requested: Locale) async -> SpeechModelStatus {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            return .unsupported
        }
        switch await AssetInventory.status(forModules: [AnalyzerSpeech.module(for: locale)]) {
        case .unsupported: return .unsupported
        case .supported: return .supported(locale)
        case .downloading: return .downloading(locale)
        case .installed: return .installed(locale)
        @unknown default: return .unsupported
        }
    }

    #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
    func request(for locale: Locale) async throws -> SpeechAssetDownload? {
        let module = AnalyzerSpeech.module(for: locale)
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return nil }
        return SpeechAssetDownload(progress: request.progress) { try await request.downloadAndInstall() }
    }
    #endif
}
#endif
