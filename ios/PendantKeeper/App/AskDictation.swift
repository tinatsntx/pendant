@preconcurrency import AVFoundation
import Foundation
import Observation
import PendantAssistant
@preconcurrency import Speech

// Phase 3b-2 (docs/keeper-ai-design.md §15): the Ask field's mic. Speech is recognized on this iPhone only
// (`requiresOnDeviceRecognition = true`), in Keeper's transcription language, with the same speech-recognition
// permission Keeper's transcription already asks for (NSSpeechRecognitionUsageDescription), plus the
// microphone. When on-device recognition isn't available the mic is off and says why
// (`AskDictationAvailability`). The dictated words only fill the question field; nothing is stored or sent.

/// The mic beside Ask's question field.
@MainActor
@Observable
final class KeeperDictation {
    /// Whether the mic can dictate, and why not; nil until first read.
    private(set) var availability: AskDictationAvailability?
    private(set) var listening = false
    /// Why the last dictation stopped early.
    private(set) var problem: String?
    @ObservationIgnored private var session: DictationSession?
    @ObservationIgnored private var onText: (@MainActor (String) -> Void)?

    /// Reads permissions and the recognizer's on-device support. Never prompts.
    func refresh() {
        availability = Self.availability(locale: Self.locale)
    }

    /// Starts dictating, asking for speech recognition and the microphone the first time. `onText` gets the
    /// words heard so far, each time they change.
    func start(_ onText: @escaping @MainActor (String) -> Void) async {
        guard !listening else { return }
        problem = nil
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await Self.requestSpeechPermission()
        }
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
        refresh()
        let locale = Self.locale
        guard availability?.isReady == true,
              SFSpeechRecognizer.authorizationStatus() == .authorized,
              AVAudioApplication.shared.recordPermission == .granted,
              let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            return
        }
        guard recognizer.isAvailable else {
            problem = "Dictation isn't ready on this iPhone just now. Type your question instead."
            return
        }
        self.onText = onText
        do {
            session = try DictationSession.begin(recognizer: recognizer, onResult: Self.resultHandler(for: self))
            listening = true
        } catch {
            self.onText = nil
            session = nil
            problem = "Dictation couldn't start. Type your question instead."
        }
    }

    /// Stops listening; the words heard so far stay in the field.
    func finish() {
        guard listening else { return }
        listening = false
        session?.finish()
    }

    /// Stops listening and drops anything still being recognized (the screen closed).
    func cancel() {
        listening = false
        onText = nil
        session?.cancel()
        session = nil
    }

    fileprivate func received(_ text: String?, isFinal: Bool, failed: Bool) {
        if let text, !text.isEmpty { onText?(text) }
        guard isFinal || failed else { return }
        if failed, listening {
            problem = "Dictation stopped. Type or try the mic again."
        }
        listening = false
        onText = nil
        session?.cancel()
        session = nil
    }

    /// Keeper's default transcription language: the language its recordings are transcribed in.
    private static var locale: Locale {
        Locale(identifier: KeeperTranscriptionLanguage.shared.choice(for: nil).localeIdentifier)
    }

    private static func availability(locale: Locale) -> AskDictationAvailability {
        let recognizer = SFSpeechRecognizer(locale: locale)
        let speech: AskDictationAvailability.Permission = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .allowed
        case .denied: .denied
        case .restricted: .restricted
        default: .notAsked
        }
        let microphone: AskDictationAvailability.Permission = switch AVAudioApplication.shared.recordPermission {
        case .granted: .allowed
        case .denied: .denied
        default: .notAsked
        }
        return .decide(speech: speech, microphone: microphone, recognizerExists: recognizer != nil,
                       onDevice: recognizer?.supportsOnDeviceRecognition ?? false,
                       language: Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
    }

    /// Built outside the main actor: Speech calls it on its own queue.
    private nonisolated static func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    /// Built outside the main actor: Speech calls it on its own queue, and it hops back to the main actor.
    private nonisolated static func resultHandler(for dictation: KeeperDictation) -> @Sendable (String?, Bool, Bool) -> Void {
        let target = WeakDictation(dictation)
        return { text, isFinal, failed in
            Task { @MainActor in target.value?.received(text, isFinal: isFinal, failed: failed) }
        }
    }
}

private final class WeakDictation: @unchecked Sendable {
    weak var value: KeeperDictation?
    init(_ value: KeeperDictation) { self.value = value }
}

/// One dictation: the microphone's audio into an on-device-only recognition request.
private final class DictationSession: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var audioActive = false

    private init() {}

    /// Starts the microphone and recognition. Built outside the main actor: the tap and the result handler
    /// run on the audio and Speech queues.
    nonisolated static func begin(recognizer: SFSpeechRecognizer,
                                  onResult: @escaping @Sendable (String?, Bool, Bool) -> Void) throws -> DictationSession {
        let session = DictationSession()
        // On this iPhone only: the request is never sent to a server.
        session.request.requiresOnDeviceRecognition = true
        session.request.shouldReportPartialResults = true
        session.request.addsPunctuation = true

        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.record, mode: .measurement, options: .duckOthers)
        try audio.setActive(true, options: .notifyOthersOnDeactivation)
        session.audioActive = true

        let input = session.engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let request = session.request
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        session.engine.prepare()
        do {
            try session.engine.start()
        } catch {
            session.cancel()
            throw error
        }
        session.task = recognizer.recognitionTask(with: request) { result, error in
            onResult(result?.bestTranscription.formattedString, result?.isFinal ?? false, error != nil)
        }
        return session
    }

    /// Stops the microphone; recognition finishes the words already heard.
    func finish() {
        stopAudio()
        request.endAudio()
    }

    /// Stops the microphone and recognition.
    func cancel() {
        stopAudio()
        task?.cancel()
        task = nil
    }

    private func stopAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        guard audioActive else { return }
        audioActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
