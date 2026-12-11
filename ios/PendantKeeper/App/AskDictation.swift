@preconcurrency import AVFoundation
import Foundation
import Observation
import PendantAssistant
@preconcurrency import Speech
import SwiftUI

// Phase 3b-2 (docs/keeper-ai-design.md §15): the Ask field's mic. Speech is recognized on this iPhone only
// (`requiresOnDeviceRecognition = true`), in Keeper's transcription language, with the same speech-recognition
// permission Keeper's transcription already asks for (NSSpeechRecognitionUsageDescription), plus the
// microphone. When on-device recognition isn't available the mic is off and says why
// (`AskDictationAvailability`). The dictated words only fill the question field; nothing is stored or sent.

/// The mic beside Ask's question field. Which dictation a callback belongs to is `AskDictationState`'s
/// (review round 1 of PR #60, F2 and F3): a late result from an earlier dictation, or a start still waiting on
/// a permission prompt when the field closed, is ignored.
@MainActor
@Observable
final class KeeperDictation {
    /// Whether the mic can dictate, and why not; nil until first read.
    private(set) var availability: AskDictationAvailability?
    private(set) var state = AskDictationState()
    /// Why the last dictation stopped early.
    private(set) var problem: String?
    @ObservationIgnored private var session: DictationSession?
    @ObservationIgnored private var onText: (@MainActor (String) -> Void)?

    var listening: Bool { state.listening }

    /// Reads permissions and the recognizer's on-device support. Never prompts.
    func refresh() {
        availability = Self.availability(locale: Self.locale)
    }

    /// Starts dictating, asking for speech recognition and the microphone the first time. `onText` gets the
    /// words heard so far, each time they change. A cancel while a permission prompt is up drops the start.
    func start(_ onText: @escaping @MainActor (String) -> Void) async {
        guard !state.listening, !state.starting else { return }
        session?.cancel()
        session = nil
        let token = state.beginStart()
        problem = nil
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await Self.requestSpeechPermission()
            guard state.isCurrent(token) else { return }
        }
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
            guard state.isCurrent(token) else { return }
        }
        refresh()
        let locale = Self.locale
        guard availability?.isReady == true,
              SFSpeechRecognizer.authorizationStatus() == .authorized,
              AVAudioApplication.shared.recordPermission == .granted,
              let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            state.startFailed(token)
            return
        }
        guard recognizer.isAvailable else {
            state.startFailed(token)
            problem = "Dictation isn't ready on this iPhone just now. Type your question instead."
            return
        }
        do {
            let opened = try DictationSession.begin(recognizer: recognizer,
                                                    onResult: Self.resultHandler(for: self, token: token))
            guard state.started(token) else {
                opened.cancel()
                return
            }
            self.onText = onText
            session = opened
        } catch is DictationNoInput {
            state.startFailed(token)
            problem = "The microphone isn't available just now. Type your question instead."
        } catch {
            state.startFailed(token)
            problem = "Dictation couldn't start. Type your question instead."
        }
    }

    /// The scene changed: coming back reads the permissions again (one turned on in Settings meanwhile turns the
    /// mic on), and `AskDictationState.shouldCancel(for:)` says whether dictation stops: an open mic stops when
    /// the app is interrupted, locked or sent to the background, but the permission alerts of the first tap
    /// never cancel the start waiting on them (review round 2 of PR #60, H1).
    func sceneChanged(_ phase: ScenePhase) {
        if phase == .active { refresh() }
        if state.shouldCancel(for: AskScenePhase(phase)) { cancel() }
    }

    /// Stops listening; the words heard so far stay in the field, and the last ones still arrive.
    func finish() {
        guard state.listening else { return }
        state.finish()
        session?.finish()
    }

    /// Stops listening and drops anything still being recognized, and any start still waiting (the field
    /// closed, or the question was sent).
    func cancel() {
        state.cancel()
        onText = nil
        session?.cancel()
        session = nil
    }

    fileprivate func received(_ token: Int, text: String?, isFinal: Bool, failed: Bool) {
        switch state.received(token, text: text, isFinal: isFinal, failed: failed) {
        case .ignore:
            return
        case .text(let words):
            onText?(words)
        case .end(let words, let reason):
            if let words { onText?(words) }
            if let reason { problem = reason }
            onText = nil
            session?.cancel()
            session = nil
        }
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

    /// Built outside the main actor: Speech calls it on its own queue, and it hops back to the main actor with
    /// the dictation's token.
    private nonisolated static func resultHandler(for dictation: KeeperDictation,
                                                  token: Int) -> @Sendable (String?, Bool, Bool) -> Void {
        let target = WeakDictation(dictation)
        return { text, isFinal, failed in
            Task { @MainActor in target.value?.received(token, text: text, isFinal: isFinal, failed: failed) }
        }
    }
}

extension AskScenePhase {
    init(_ phase: ScenePhase) {
        switch phase {
        case .active: self = .active
        case .inactive: self = .inactive
        default: self = .background
        }
    }
}

private final class WeakDictation: @unchecked Sendable {
    weak var value: KeeperDictation?
    init(_ value: KeeperDictation) { self.value = value }
}

/// The microphone gives no usable audio just now.
private struct DictationNoInput: Error {}

/// One dictation: the microphone's audio into an on-device-only recognition request.
private final class DictationSession: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var audioActive = false

    private init() {}

    /// A session dropped without a cancel still stops the microphone and recognition and closes the record
    /// session (review round 2 of PR #60, Gemini K4). Cancelling twice does nothing more.
    deinit { cancel() }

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
        // No usable input (no microphone, or a route change under way): installing a tap with this format raises
        // an exception nothing can catch, so stop here and say why (review round 1 of PR #60, Gemini G1).
        guard format.sampleRate > 0, format.channelCount > 0 else {
            session.cancel()
            throw DictationNoInput()
        }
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

    /// The tap and the engine only exist once the audio session is active, so a second stop (or `deinit` after
    /// `cancel`) touches nothing (Gemini, review round 2 of PR #60).
    private func stopAudio() {
        guard audioActive else { return }
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        audioActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
