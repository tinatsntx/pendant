import PendantTranscripts
import SwiftUI

/// Shows whether the iOS 18–25 recognizer can transcribe one language on this device, or why not.
/// It reads installed state and existing permission only: it never prompts, requests or downloads.
public struct OnDeviceRecognizerStatusView: View {
    private let request: TranscriptionLocale

    @Environment(\.scenePhase) private var scenePhase
    @State private var status: OnDeviceRecognizerStatus?

    public init(locale: Locale = .current, allowsEnglishFallback: Bool = true) {
        self.request = TranscriptionLocale(locale: locale, allowsEnglishFallback: allowsEnglishFallback)
    }

    public var body: some View {
        Group {
            switch status {
            case .available(let selected):
                Label("On-device \(Self.language(for: selected)) recognizer installed (\(selected.identifier))",
                      systemImage: "checkmark.circle")
            case .unavailable(let reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
            case nil:
                ProgressView("Checking on-device recognizer…")
            }
        }
        // Recheck on return to the app: the owner may have added a dictation language in Settings.
        .task(id: TaskKey(request: request, active: scenePhase == .active)) {
            guard scenePhase == .active else { return }
            status = OnDeviceTranscriber(request, mayRequestAuthorization: false).onDeviceRecognizerStatus
        }
    }

    private struct TaskKey: Hashable {
        let request: TranscriptionLocale
        let active: Bool
    }

    private static func language(for locale: Locale) -> String {
        let code = locale.language.languageCode?.identifier ?? locale.identifier
        return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? locale.identifier
    }
}
