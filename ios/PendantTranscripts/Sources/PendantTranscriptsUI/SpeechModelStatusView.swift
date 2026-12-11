import PendantTranscripts
import SwiftUI

/// Use in Archive or Settings to inspect the model and optionally install it.
/// A language the owner chose passes `allowsEnglishFallback: false`, so the view shows and
/// downloads that language's model, or says it is unavailable, instead of the US English one.
@available(iOS 26, macOS 26, *)
public struct SpeechModelStatusView: View {
    private let request: TranscriptionLocale
    private let transcribe: (() -> Void)?
    private let onObservedInstall: (@MainActor () -> Void)?

    /// `onObservedInstall` runs when the status check sees the model become installed by a download this view
    /// did not run (another view, an earlier instance of this one, or the system). This view's own download
    /// reports its end through `SpeechWorkInProgressKey` instead.
    public init(locale: Locale = .current, allowsEnglishFallback: Bool = true,
                onObservedInstall: (@MainActor () -> Void)? = nil) {
        self.request = TranscriptionLocale(locale: locale, allowsEnglishFallback: allowsEnglishFallback)
        self.transcribe = nil
        self.onObservedInstall = onObservedInstall
    }

    init(locale: Locale, allowsEnglishFallback: Bool, transcribe: (() -> Void)?) {
        self.request = TranscriptionLocale(locale: locale, allowsEnglishFallback: allowsEnglishFallback)
        self.transcribe = transcribe
        self.onObservedInstall = nil
    }

    public var body: some View {
        ModelControls(request: request, transcribe: transcribe, onObservedInstall: onObservedInstall)
            .id(request)
    }
}

@available(iOS 26, macOS 26, *)
private struct ModelControls: View {
    let request: TranscriptionLocale
    let transcribe: (() -> Void)?
    let onObservedInstall: (@MainActor () -> Void)?
    private var locale: Locale { request.locale }

    @Environment(\.scenePhase) private var scenePhase
    @State private var status: SpeechModelStatus?
    @State private var fallbackAvailable = false
    @State private var installation: Task<Void, Never>?
    @State private var progress: Progress?
    @State private var cancelling = false
    @State private var message: String?

    init(request: TranscriptionLocale, transcribe: (() -> Void)?, onObservedInstall: (@MainActor () -> Void)?) {
        self.request = request
        self.transcribe = transcribe
        self.onObservedInstall = onObservedInstall
    }

    private var shouldCheckStatus: Bool { scenePhase == .active && installation == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if installation != nil {
                if let progress {
                    ProgressView(progress)
                } else {
                    ProgressView("Preparing download…")
                }
                Button(cancelling ? "Cancelling…" : "Cancel", role: .cancel) {
                    cancelling = true
                    installation?.cancel()
                }
                .disabled(cancelling)
            } else if let status {
                modelInfo(status)
                if let transcribe, status.preferredEngine(legacyAvailable: fallbackAvailable) == .recognizer {
                    Button("Transcribe with on-device recognition", systemImage: "waveform", action: transcribe)
                }
            } else {
                ProgressView("Checking speech model…")
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .transformPreference(SpeechWorkInProgressKey.self) { [busy = installation != nil] value in value = value || busy }
        .task(id: shouldCheckStatus) {
            guard shouldCheckStatus else { return }
            let installer = SpeechAssetInstaller(locale: locale, allowsEnglishFallback: request.allowsEnglishFallback)
            repeat {
                let current = await installer.status()
                guard !Task.isCancelled, shouldCheckStatus else { return }
                fallbackAvailable = OnDeviceTranscriber(request).fallbackAvailable
                // A download this view did not run just finished. Its own download sets `.installed` before
                // this check runs again, so that one is reported only through `SpeechWorkInProgressKey`.
                if current.isNewlyInstalled(after: status) { onObservedInstall?() }
                status = current
                if case .installed = current { message = nil }
                // Another view or app may already have requested this model.
                guard case .downloading = current else { return }
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { installation?.cancel() }
        }
        .onDisappear { installation?.cancel() }
    }

    @ViewBuilder private func modelInfo(_ status: SpeechModelStatus) -> some View {
        switch status {
        case .installed(let assetLocale):
            if let transcribe {
                Button("Transcribe", systemImage: "waveform", action: transcribe)
            } else {
                Label("\(language(for: assetLocale)) speech model installed", systemImage: "checkmark.circle")
            }
        case .supported(let assetLocale):
            #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
            Text(downloadDescription(for: assetLocale)).font(.footnote)
            Button("Download speech model", systemImage: "arrow.down.circle") { startDownload(for: assetLocale) }
                .disabled(scenePhase != .active)
            #else
            Text("The \(language(for: assetLocale)) speech model is not installed.")
            #endif
        case .downloading(let assetLocale):
            ProgressView("Waiting for the \(language(for: assetLocale)) speech model…")
        case .unsupported:
            Text(request.allowsEnglishFallback
                 ? "The speech model is unavailable on this device for the selected language."
                 : "Apple's \(language(for: locale)) speech model is unavailable on this device.")
                .font(.footnote)
        }
    }

    private func language(for locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? locale.identifier
        return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? locale.identifier
    }

    #if PENDANT_ALLOW_SPEECH_ASSET_INSTALL
    private func downloadDescription(for locale: Locale) -> String {
        #if os(macOS)
        "Apple downloads its \(language(for: locale)) speech model to this Mac once. Recordings and transcripts never leave the Mac."
        #else
        "Apple downloads its \(language(for: locale)) speech model to this iPhone once. Recordings and transcripts never leave the phone."
        #endif
    }

    private func startDownload(for assetLocale: Locale) {
        guard scenePhase == .active, installation == nil, status?.downloadLocale == assetLocale else { return }
        progress = nil
        message = nil
        cancelling = false
        installation = Task {
            defer {
                installation = nil
                progress = nil
                cancelling = false
            }
            do {
                try await SpeechAssetInstaller(locale: locale, allowsEnglishFallback: request.allowsEnglishFallback)
                    .install(for: assetLocale) { progress = $0 }
                status = .installed(assetLocale)
            } catch is CancellationError {
                message = "Speech model download cancelled."
            } catch {
                message = error.localizedDescription
            }
        }
    }
    #endif
}
