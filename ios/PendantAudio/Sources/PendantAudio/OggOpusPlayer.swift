import AVFoundation
import Foundation
import Observation

// Playing imported Ogg Opus (parity plan phase 6a-3, docs/keeper-ai-design.md §22). The player takes bytes only through
// `OggOpusByteSource`, which its owner opens and checks: it has no URL, file or share API of its own.

/// What the player shows when it can't play. The message is fixed text with no path or content: the player makes one
/// from `OggOpusError`, passes one its source's owner made as is, and replaces any other error with a generic message.
public struct OggOpusFailure: Error, Sendable, Equatable, LocalizedError {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }

    static let generic = OggOpusFailure("The audio couldn't be played.")

    static func from(_ error: any Error) -> OggOpusFailure {
        if let failure = error as? OggOpusFailure { return failure }
        if let error = error as? OggOpusError, let message = error.errorDescription { return OggOpusFailure(message) }
        return generic
    }
}

/// Why playback paused by itself. It never resumes by itself.
public enum OggOpusPause: Sendable, Equatable {
    /// A call, an alarm or another app took the audio.
    case interrupted
    /// The headphones or speaker it was playing through went away.
    case routeLost
    /// The iPhone's audio system restarted or changed.
    case audioReset

    public var message: String {
        switch self {
        case .interrupted: "Paused because a call or another app took the audio."
        case .routeLost: "Paused because the headphones or speaker disconnected."
        case .audioReset: "Paused because the iPhone's audio changed."
        }
    }
}

/// Where decoded audio goes. The app uses `OggOpusEngineOutput`; tests use a stand-in, so no audio hardware is touched.
@MainActor
protocol OggOpusOutput: AnyObject {
    /// Called when the output paused by itself.
    var onPause: (@MainActor (OggOpusPause) -> Void)? { get set }
    /// Seconds rendered since the last `reset`, counted from the first `play`.
    var renderedTime: TimeInterval { get }
    /// Activates the spoken-audio session and starts rendering in `format`.
    func start(format: AVAudioFormat) throws
    /// Queues a chunk. `played` runs once, on any thread, when it has played or been dropped by `reset`.
    func schedule(_ chunk: OggOpusPCMChunk, played: @escaping @Sendable () -> Void)
    /// Starts rendering what is queued.
    func play()
    /// Drops everything queued and starts the time count again.
    func reset()
    /// Stops rendering and releases the audio session so other audio can resume.
    func release()
    /// Releases everything for good.
    func shutdown()
}

/// Plays one checked Ogg Opus stream on this device: prepare, then play, pause, seek, skip and stop. Nothing plays until
/// `play()` is called. Call `close()` before discarding the player to release the audio session and remove its
/// notification observers.
///
/// - **One run at a time.** Every prepare, seek, pause and stop starts a new ticket, and a late result from an earlier
///   one (a slow check, a decoded chunk, a finished buffer) is dropped. Preparing again closes what was loaded, so two
///   streams never overlap.
/// - **Off the main actor.** Opening, checking (`OggOpusStream.scan`) and decoding (`OggOpusDecodeWorker`) run off the
///   main actor and stop when cancelled.
/// - **Bounded.** At most three chunks of about half a second are decoded ahead; nothing is written to a file.
/// - **Stops by itself** when the audio is interrupted or its route goes, and never resumes by itself.
@MainActor
@Observable
public final class OggOpusPlayer {
    public enum Phase: Sendable, Equatable {
        /// Nothing loaded.
        case idle
        /// Opening and checking the audio.
        case preparing
        /// Loaded and not playing.
        case ready
        case playing
        case failed(OggOpusFailure)
    }

    /// Chunks decoded and queued ahead of what is playing.
    static let chunksAhead = 3

    public private(set) var phase: Phase = .idle
    public private(set) var duration: TimeInterval = 0
    /// Seconds into the audio. Updated while playing by `trackPosition()`.
    public private(set) var position: TimeInterval = 0
    /// Why playback last stopped by itself, or why it couldn't start; cleared by the next play.
    public private(set) var message: String?

    public var isPlaying: Bool { phase == .playing }
    public var isLoaded: Bool { phase == .ready || phase == .playing }
    /// Whether it played to the end; Play starts again from the beginning.
    public var atEnd: Bool { phase == .ready && duration > 0 && position >= duration }

    private let makeOutput: @MainActor () -> any OggOpusOutput
    @ObservationIgnored private var output: (any OggOpusOutput)?
    @ObservationIgnored private var source: (any OggOpusByteSource)?
    @ObservationIgnored private var info: OggOpusStreamInfo?
    @ObservationIgnored private var loadTicket = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var playTicket = 0
    @ObservationIgnored private var worker: OggOpusDecodeWorker?
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    @ObservationIgnored private var queued = 0
    @ObservationIgnored private var decodeEnded = false
    @ObservationIgnored private var rendering = false
    @ObservationIgnored private var segmentStart: TimeInterval = 0

    public convenience init() {
        self.init(output: { OggOpusEngineOutput() })
    }

    init(output: @escaping @MainActor () -> any OggOpusOutput) {
        makeOutput = output
    }

    // MARK: Loading

    /// Closes whatever was loaded, then opens and checks the audio `open` returns, off the main actor. Errors `open`
    /// throws should be `OggOpusFailure` with fixed text; any other error shows a generic message.
    public func prepare(_ open: @escaping @Sendable () async throws -> any OggOpusByteSource) {
        close()
        phase = .preparing
        let ticket = loadTicket
        loadTask = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { try await OggOpusPlayer.load(open) }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            self?.loaded(result, ticket: ticket)
        }
    }

    nonisolated private static func load(
        _ open: @Sendable () async throws -> any OggOpusByteSource
    ) async throws -> (any OggOpusByteSource, OggOpusStreamInfo) {
        let source = try await open()
        try Task.checkCancellation()
        let info = try OggOpusStream.scan(source)
        return (source, info)
    }

    private func loaded(_ result: Result<(any OggOpusByteSource, OggOpusStreamInfo), any Error>, ticket: Int) {
        guard ticket == loadTicket, phase == .preparing else { return }
        loadTask = nil
        switch result {
        case .success(let loaded):
            source = loaded.0
            info = loaded.1
            duration = loaded.1.duration
            position = 0
            phase = .ready
        case .failure(let error):
            phase = error is CancellationError ? .idle : .failed(OggOpusFailure.from(error))
        }
    }

    /// Stops and forgets everything: the audio, its checks and any work under way. For leaving the page, an import, or
    /// another window taking its place.
    public func close() {
        loadTicket += 1
        loadTask?.cancel()
        loadTask = nil
        stopRun()
        output?.shutdown()
        output = nil
        source = nil
        info = nil
        phase = .idle
        duration = 0
        position = 0
        message = nil
    }

    /// For the app leaving the screen or the iPhone locking: pauses, releases the audio hardware, and drops a check
    /// still under way. Loaded audio stays loaded, at the same position.
    public func suspend() {
        switch phase {
        case .playing: pause()
        case .preparing: close()
        case .idle, .ready, .failed: break
        }
        output?.shutdown()
        output = nil
    }

    // MARK: Playing

    public func play() {
        guard phase == .ready, let source, let info else { return }
        guard let format = OggOpusPCMReader.format(channels: info.channels) else {
            phase = .failed(OggOpusFailure.from(OggOpusError.decoderUnavailable))
            return
        }
        if position >= duration { position = 0 }
        let output = self.output ?? makeOutput()
        self.output = output
        output.onPause = { [weak self] reason in self?.paused(by: reason) }
        do {
            try output.start(format: format)
        } catch {
            output.release()
            message = "The audio couldn't start. Try again."
            return
        }
        message = nil
        phase = .playing
        startRun(at: position, source: source, info: info)
    }

    public func pause() {
        guard phase == .playing else { return }
        position = currentPosition()
        stopRun()
        output?.release()
        phase = .ready
    }

    /// Back to the start, not playing.
    public func stop() {
        guard isLoaded else { return }
        stopRun()
        output?.release()
        position = 0
        phase = .ready
    }

    /// Moves to `time` seconds, clamped to the audio. Playing goes on from there.
    public func seek(to time: TimeInterval) {
        guard isLoaded, time.isFinite, let source, let info else { return }
        position = info.clamped(time)
        if phase == .playing { startRun(at: position, source: source, info: info) }
    }

    /// Moves `seconds` forward, or back for a negative number.
    public func skip(by seconds: TimeInterval) {
        guard isLoaded else { return }
        seek(to: (phase == .playing ? currentPosition() : position) + seconds)
    }

    /// While playing, refreshes `position` four times a second. Returns when playback stops or the task is cancelled.
    public func trackPosition() async {
        while phase == .playing && !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            if phase == .playing { position = currentPosition() }
        }
    }

    // MARK: One run

    private func currentPosition() -> TimeInterval {
        guard let info, let output, rendering else { return position }
        return info.clamped(segmentStart + output.renderedTime)
    }

    private func startRun(at time: TimeInterval, source: any OggOpusByteSource, info: OggOpusStreamInfo) {
        stopRun()
        segmentStart = time
        worker = OggOpusDecodeWorker(source: source, info: info, start: time)
        fill(playTicket)
    }

    /// Ends the current run: later chunks, finished buffers and errors from it are dropped.
    private func stopRun() {
        playTicket += 1
        fillTask?.cancel()
        fillTask = nil
        worker = nil
        queued = 0
        decodeEnded = false
        rendering = false
        output?.reset()
    }

    private func fill(_ ticket: Int) {
        guard ticket == playTicket, fillTask == nil, !decodeEnded, let worker else { return }
        fillTask = Task { [weak self] in
            await self?.feed(worker, ticket: ticket)
        }
    }

    private func feed(_ worker: OggOpusDecodeWorker, ticket: Int) async {
        defer { if ticket == playTicket { fillTask = nil } }
        while ticket == playTicket, queued < Self.chunksAhead, !decodeEnded {
            let chunk: OggOpusPCMChunk?
            do {
                chunk = try await worker.next()
            } catch is CancellationError {
                return
            } catch {
                if ticket == playTicket { failed(error) }
                return
            }
            guard ticket == playTicket, !Task.isCancelled, let output else { return }
            guard let chunk else {
                decodeEnded = true
                break
            }
            queued += 1
            let player = self
            output.schedule(chunk) { Task { @MainActor in player.played(ticket) } }
            if !rendering {
                rendering = true
                output.play()
            }
        }
        finishIfDone(ticket)
    }

    private func played(_ ticket: Int) {
        guard ticket == playTicket else { return }
        queued -= 1
        if decodeEnded {
            finishIfDone(ticket)
        } else {
            fill(ticket)
        }
    }

    private func finishIfDone(_ ticket: Int) {
        guard ticket == playTicket, decodeEnded, queued == 0, phase == .playing else { return }
        stopRun()
        output?.release()
        position = duration
        phase = .ready
    }

    private func failed(_ error: any Error) {
        stopRun()
        output?.release()
        phase = .failed(OggOpusFailure.from(error))
    }

    private func paused(by reason: OggOpusPause) {
        if phase == .playing {
            pause()
            message = reason.message
        }
        if reason == .audioReset {
            output?.shutdown()
            output = nil
        }
    }
}

/// The output on this device: an `AVAudioEngine` player node, with the spoken-audio playback session active only while
/// playing. Interruptions, a lost route and an audio reset are reported, never resumed from.
@MainActor
final class OggOpusEngineOutput: OggOpusOutput {
    var onPause: (@MainActor (OggOpusPause) -> Void)?
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var connected: AVAudioFormat?
    private var observers: [any NSObjectProtocol] = []
    #if os(iOS)
    private var sessionActive = false
    #endif

    init() {
        engine.attach(node)
        observe()
    }

    var renderedTime: TimeInterval {
        guard let now = node.lastRenderTime, let time = node.playerTime(forNodeTime: now), time.sampleRate > 0 else { return 0 }
        return max(0, Double(time.sampleTime) / time.sampleRate)
    }

    func start(format: AVAudioFormat) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        sessionActive = true
        #endif
        if connected != format {
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            connected = format
        }
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    func schedule(_ chunk: OggOpusPCMChunk, played: @escaping @Sendable () -> Void) {
        node.scheduleBuffer(chunk.buffer, completionCallbackType: .dataPlayedBack) { _ in played() }
    }

    func play() { node.play() }

    func reset() { node.stop() }

    func release() {
        node.stop()
        engine.stop()
        #if os(iOS)
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    func shutdown() {
        release()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        onPause = nil
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onPause?(.audioReset) }
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = type == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated { if began { self?.onPause?(.interrupted) } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let lost = reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            MainActor.assumeIsolated { if lost { self?.onPause?(.routeLost) } }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onPause?(.audioReset) }
        })
        #endif
    }
}
