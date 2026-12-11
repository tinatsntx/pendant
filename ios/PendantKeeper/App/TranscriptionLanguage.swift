import Foundation

/// The languages Keeper transcribes in: the owner records English and Spanish
/// (docs/keeper-ai-design.md decision 5). Other languages are later work.
enum TranscriptionLanguage: String, CaseIterable, Identifiable, Sendable {
    case english, spanish

    var id: Self { self }

    var title: String {
        switch self {
        case .english: "English"
        case .spanish: "Spanish"
        }
    }

    var languageCode: String {
        switch self {
        case .english: "en"
        case .spanish: "es"
        }
    }

    /// Used when the iPhone's own language is a different one. [A] US regions, where the owner records.
    var fallbackLocaleIdentifier: String {
        switch self {
        case .english: "en_US"
        case .spanish: "es_US"
        }
    }
}

/// The default for new automatic and manual transcriptions.
enum TranscriptionLanguageDefault: String, CaseIterable, Identifiable, Sendable {
    /// The iPhone's language, with the engines' long-standing US English fallback, as before this setting.
    case system
    case english
    case spanish

    var id: Self { self }

    var language: TranscriptionLanguage? {
        switch self {
        case .system: nil
        case .english: .english
        case .spanish: .spanish
        }
    }

    var title: String { language?.title ?? "iPhone language" }
}

/// The locale one transcription asks Apple's on-device engines for.
struct TranscriptionLanguageChoice: Hashable, Sendable {
    let localeIdentifier: String
    /// Only the System default keeps the engines' US English fallback. A chosen language never
    /// becomes another one: without its engine, Keeper shows the reason instead.
    let allowsEnglishFallback: Bool
}

enum TranscriptionLanguageResolver {
    /// A per-recording override wins over the default.
    static func choice(defaultLanguage: TranscriptionLanguageDefault, override: TranscriptionLanguage?,
                       systemLocaleIdentifier: String) -> TranscriptionLanguageChoice {
        guard let language = override ?? defaultLanguage.language else {
            return TranscriptionLanguageChoice(localeIdentifier: systemLocaleIdentifier, allowsEnglishFallback: true)
        }
        return TranscriptionLanguageChoice(localeIdentifier: localeIdentifier(for: language, systemLocaleIdentifier: systemLocaleIdentifier),
                                           allowsEnglishFallback: false)
    }

    /// Keep the iPhone's region when the iPhone already uses the chosen language (es_MX stays es_MX),
    /// otherwise use the language's US locale. The engines then map it to an installed equivalent.
    static func localeIdentifier(for language: TranscriptionLanguage, systemLocaleIdentifier: String) -> String {
        let base = systemLocaleIdentifier.split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
        let parts = base.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        guard let code = parts.first?.lowercased(), code == language.languageCode else {
            return language.fallbackLocaleIdentifier
        }
        func isRegion(_ part: String) -> Bool {
            (part.count == 2 && part.allSatisfy { $0.isASCII && $0.isLetter })
                || (part.count == 3 && part.allSatisfy { $0.isASCII && $0.isNumber })
        }
        // Stop at the first singleton (`-u-`, `-x-`): extension keys such as `ca` are not regions.
        guard let region = parts.dropFirst().prefix(while: { $0.count > 1 }).first(where: isRegion) else {
            return language.fallbackLocaleIdentifier
        }
        return "\(code)_\(region.uppercased())"
    }
}

/// The transcription language default and per-recording overrides, kept in one small JSON file owned
/// by this code (not the transcript store, whose record format stays as it is until issue #37).
/// An override applies the next time its recording is transcribed; it never rewrites a saved transcript.
final class TranscriptionLanguageSettings: @unchecked Sendable {
    private struct Stored: Codable {
        var version: Int? = 1
        var defaultLanguage: String?
        var overrides: [String: String]?
    }

    private let file: URL
    private let lock = NSLock()
    private var defaultValue: TranscriptionLanguageDefault
    private var overrideValues: [String: TranscriptionLanguage]

    /// A missing or unreadable file reads as the System default with no overrides; unknown values
    /// (a language from a later version) are ignored.
    init(file: URL) {
        self.file = file
        let stored = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        defaultValue = stored?.defaultLanguage.flatMap(TranscriptionLanguageDefault.init(rawValue:)) ?? .system
        overrideValues = (stored?.overrides ?? [:]).compactMapValues(TranscriptionLanguage.init(rawValue:))
    }

    var defaultLanguage: TranscriptionLanguageDefault {
        lock.withLock { defaultValue }
    }

    func override(for recordingID: String) -> TranscriptionLanguage? {
        lock.withLock { overrideValues[recordingID] }
    }

    func setDefaultLanguage(_ language: TranscriptionLanguageDefault) throws {
        try update { $0.defaultValue = language }
    }

    /// nil clears the override, so the recording follows the default again.
    func setOverride(_ language: TranscriptionLanguage?, for recordingID: String) throws {
        try update { $0.overrideValues[recordingID] = language }
    }

    /// nil asks for the default (Archive's speech section shows that language's engine).
    func choice(for recordingID: String?, systemLocaleIdentifier: String = Locale.current.identifier) -> TranscriptionLanguageChoice {
        let (defaultLanguage, override) = lock.withLock { (defaultValue, recordingID.flatMap { overrideValues[$0] }) }
        return TranscriptionLanguageResolver.choice(defaultLanguage: defaultLanguage, override: override,
                                                    systemLocaleIdentifier: systemLocaleIdentifier)
    }

    /// The file is written before memory changes, so a failed write leaves the earlier choice in force.
    private func update(_ change: (TranscriptionLanguageSettings) -> Void) throws {
        try lock.withLock {
            let previous = (defaultValue, overrideValues)
            change(self)
            let stored = Stored(defaultLanguage: defaultValue.rawValue, overrides: overrideValues.mapValues(\.rawValue))
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let data = try encoder.encode(stored)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            } catch {
                (defaultValue, overrideValues) = previous
                throw error
            }
        }
    }
}

#if !SWIFT_PACKAGE
import Observation
import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI

extension TranscriptionLanguageSettings {
    /// One instance per process, shared by Archive, recording details and the automatic queue.
    static let shared = TranscriptionLanguageSettings(
        file: URL.applicationSupportDirectory.appending(path: "Keeper settings/transcription-language.json"))

    /// The automatic queue reads this for each pending recording, to check its engine before export
    /// and again when it is transcribed.
    func transcriptionLocale(for recordingID: String?) -> TranscriptionLocale {
        choice(for: recordingID).transcriptionLocale
    }
}

extension TranscriptionLanguageChoice {
    var transcriptionLocale: TranscriptionLocale {
        TranscriptionLocale(locale: Locale(identifier: localeIdentifier), allowsEnglishFallback: allowsEnglishFallback)
    }
}

extension KeeperAutomation {
    /// A language choice changed or a speech engine may have become available: refresh the queue so a
    /// recording blocked by a missing engine gets a charging wake once it can be served.
    func transcriptionEnginesChanged() { manualTranscriptSaved() }
}

/// Views observe this; it writes through to `TranscriptionLanguageSettings.shared`.
@MainActor
@Observable
final class KeeperTranscriptionLanguage {
    static let shared = KeeperTranscriptionLanguage(settings: .shared)

    private let settings: TranscriptionLanguageSettings
    private(set) var defaultLanguage: TranscriptionLanguageDefault
    private var overrides: [String: TranscriptionLanguage?] = [:]
    private(set) var problem: String?

    init(settings: TranscriptionLanguageSettings) {
        self.settings = settings
        defaultLanguage = settings.defaultLanguage
    }

    func setDefaultLanguage(_ language: TranscriptionLanguageDefault) {
        do {
            try settings.setDefaultLanguage(language)
            problem = nil
        } catch {
            problem = "Keeper could not save the transcription language. \(error.localizedDescription)"
        }
        defaultLanguage = settings.defaultLanguage
    }

    func override(for recordingID: String) -> TranscriptionLanguage? {
        if let cached = overrides[recordingID] { return cached }
        return settings.override(for: recordingID)
    }

    func setOverride(_ language: TranscriptionLanguage?, for recordingID: String) {
        do {
            try settings.setOverride(language, for: recordingID)
            problem = nil
        } catch {
            problem = "Keeper could not save this recording's language. \(error.localizedDescription)"
        }
        overrides[recordingID] = .some(settings.override(for: recordingID))
    }

    func choice(for recordingID: String?) -> TranscriptionLanguageChoice {
        // Read the observed values so a view redraws when either changes.
        _ = defaultLanguage
        if let recordingID { _ = override(for: recordingID) }
        return settings.choice(for: recordingID)
    }
}

/// Archive's speech section: the default language and the chosen language's on-device engine.
struct KeeperSpeechLanguageSection: View {
    private var model: KeeperTranscriptionLanguage { .shared }
    @Environment(KeeperAutomation.self) private var automation
    /// A running model download is cancelled if its view is rebuilt for another language.
    @State private var downloading = false

    var body: some View {
        Section {
            Picker("Transcription language", selection: Binding(get: { model.defaultLanguage }, set: {
                model.setDefaultLanguage($0)
                automation.transcriptionEnginesChanged()
            })) {
                ForEach(TranscriptionLanguageDefault.allCases) { Text($0.title).tag($0) }
            }
            .disabled(downloading)
            let request = model.choice(for: nil).transcriptionLocale
            Group {
                if #available(iOS 26, *) {
                    SpeechModelStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback) {
                        automation.transcriptionEnginesChanged()
                    }
                } else {
                    OnDeviceRecognizerStatusView(locale: request.locale, allowsEnglishFallback: request.allowsEnglishFallback)
                }
            }
            .onPreferenceChange(SpeechWorkInProgressKey.self) { busy in MainActor.assumeIsolated { downloading = busy } }
            // The status view cancels its download when it leaves; it may unmount before reporting false.
            .onDisappear { downloading = false }
            // A finished (or cancelled) download may make blocked recordings servable. A return from
            // Settings is handled at the app root (`PendantKeeperApp`), which is always on screen.
            .onChange(of: downloading) { _, busy in if !busy { automation.transcriptionEnginesChanged() } }
            if downloading {
                Text("The language can be changed once the download finishes or is cancelled.").font(.footnote)
            }
            if let problem = model.problem {
                Text(problem).font(.footnote)
            }
        } header: {
            Text("Speech model")
        } footer: {
            Text("Used for new automatic and manual transcriptions. A recording can choose its own language on its screen. Saved transcripts stay as they are until you transcribe them again.")
        }
    }
}

/// A recording's language override, shown above its Transcribe button.
struct KeeperRecordingLanguagePicker: View {
    let recordingID: String
    /// A transcription or model download is running; changing the language would cancel it.
    var busy = false
    private var model: KeeperTranscriptionLanguage { .shared }
    @Environment(KeeperAutomation.self) private var automation

    var body: some View {
        Picker("Language", selection: Binding(get: { model.override(for: recordingID) }, set: {
            model.setOverride($0, for: recordingID)
            automation.transcriptionEnginesChanged()
        })) {
            Text("Default (\(model.defaultLanguage.title))").tag(TranscriptionLanguage?.none)
            ForEach(TranscriptionLanguage.allCases) { Text($0.title).tag(TranscriptionLanguage?.some($0)) }
        }
        .disabled(busy)
        if busy {
            Text("The language can be changed once this transcription or download finishes or is cancelled.").font(.footnote)
        }
        if let problem = model.problem {
            Text(problem).font(.footnote)
        }
    }
}
#endif
