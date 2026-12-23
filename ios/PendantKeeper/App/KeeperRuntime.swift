import Foundation
import PendantCore

/// The name the owner sees: the bundle's display name, which the project sets to "Pendant Keeper" for
/// every build, from Xcode or GitHub Actions.
enum KeeperAppName {
    static let display: String = {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        return name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? "Pendant Keeper"
    }()
}

/// Ordinary sync commands. Storage freeing uses a separate typed sink.
enum KeeperCommand: String, CaseIterable, Codable {
    case status, startBatch, stopBatch

    func packet(index: UInt32) throws -> Data {
        let command: CommandPolicy
        switch self {
        case .status: command = .getStatus
        case .startBatch: command = .downloadPages(batch: true, realtime: false)
        case .stopBatch: command = .downloadPages(batch: false, realtime: false)
        }
        return try command.encode(messageIndex: index, requestID: UInt64(index))
    }
}

/// Ordinary packets remain limited to status, batch start and stop.
/// Only the dedicated clock path can supply a phone time.
#if SWIFT_PACKAGE
// The app declares this type alongside its audited GATT sink in KeeperBluetooth.swift.
enum KeeperWriteBoundary {}
#endif

extension KeeperWriteBoundary {
    static func clockPacket(milliseconds: UInt64, index: UInt32) throws -> Data {
        try CommandPolicy.setTime(milliseconds: milliseconds).encode(messageIndex: index, requestID: UInt64(index))
    }

    static func send(_ packet: Data, index: UInt32, clockMilliseconds: UInt64? = nil, transmit: (Data) -> Void) throws {
        if let clockMilliseconds {
            guard try packet == clockPacket(milliseconds: clockMilliseconds, index: index) else { throw CoreError.invalidScope }
            return transmit(packet)
        }
        let allowed: [CommandPolicy] = [.getStatus, .downloadPages(batch: true, realtime: false),
                                        .downloadPages(batch: false, realtime: false)]
        guard try allowed.contains(where: { try $0.encode(messageIndex: index, requestID: UInt64(index)) == packet }) else {
            throw CoreError.invalidScope
        }
        transmit(packet)
    }
}

enum KeeperRadioEvent {
    case clockWritten, clockWriteFailed
    /// `linked` is the physical connection. `ready` follows once service discovery and notifications succeed.
    case found(UUID, String), linked, ready, payload(Data), invalidPayload(Data, String), wrote(KeeperCommand), statusWritten(UInt32), storageFreeWritten, disconnected(String?, detail: String? = nil), failed(String)
    /// One raw GATT notification of this many bytes. Sent for every notification before the reassembler sees it, and
    /// so before any `payload` or `invalidPayload` it produces, so traffic that completes no message still counts.
    case notified(Int)
    /// The system ended a connect request before the physical link because the recorder never answered.
    case unreachable(String)
    /// The error behind the next event is a pairing or encryption error. Information only: the event that ends the
    /// connection still follows, unchanged.
    case pairing(KeeperPairingProblem)
}

/// Why the system ended a connect request before the physical link.
enum KeeperConnectFailure: Equatable {
    /// The recorder never answered, as when it is out of range. The same as a search that times out.
    case unreachable
    /// Anything range does not explain, such as pairing, encryption or an unknown error. It backs off.
    case problem

    /// `CBErrorDomain`. The SwiftPM build has no CoreBluetooth, so the domain is compared as text.
    static let coreBluetoothDomain = "CBErrorDomain"
    /// `CBError.Code.connectionTimeout`: the peer did not answer the connection request in time.
    static let connectionTimeout = 6

    /// Only `connectionTimeout` qualifies. It is the one code that says the peer never answered.
    /// `connectionFailed` (10) and `peripheralDisconnected` (7) do not say why, so a fault could hide behind them.
    /// Pairing and encryption codes are real problems: `peerRemovedPairingInformation` (14),
    /// `encryptionTimedOut` (15) and `tooManyLEPairedDevices` (16). `KeeperPairingProblem` tells them apart.
    /// So are `unknownDevice` (12),
    /// any other domain such as an ATT authorization error, and a missing error.
    init(domain: String?, code: Int?) {
        self = domain == Self.coreBluetoothDomain && code == Self.connectionTimeout ? .unreachable : .problem
    }
}

/// A Bluetooth error that says pairing or encryption failed, rather than that the link dropped or never formed.
/// The two domains reuse the same numbers (ATT 14 is "unlikely error"), so both must match. The values are those of
/// Apple's `CBError.Code` and `CBATTError.Code`; the SwiftPM build has no CoreBluetooth to name them.
// UNVERIFIED: none of these has been seen from the owner's Pendant.
enum KeeperPairingProblem: String, Codable, CaseIterable {
    /// `CBError.peerRemovedPairingInformation`: the Pendant no longer has this iPhone's pairing.
    case removedByPendant
    /// `CBError.encryptionTimedOut`.
    case encryptionTimedOut
    /// `CBError.tooManyLEPairedDevices`.
    case tooManyDevices
    /// `CBATTError.insufficientAuthentication`.
    case notAuthenticated
    /// `CBATTError.insufficientEncryptionKeySize`.
    case keyTooShort
    /// `CBATTError.insufficientEncryption`.
    case notEncrypted

    static let attributeDomain = "CBATTErrorDomain"

    init?(domain: String, code: Int) {
        switch (domain, code) {
        case (KeeperConnectFailure.coreBluetoothDomain, 14): self = .removedByPendant
        case (KeeperConnectFailure.coreBluetoothDomain, 15): self = .encryptionTimedOut
        case (KeeperConnectFailure.coreBluetoothDomain, 16): self = .tooManyDevices
        case (Self.attributeDomain, 5): self = .notAuthenticated
        case (Self.attributeDomain, 12): self = .keyTooShort
        case (Self.attributeDomain, 15): self = .notEncrypted
        default: return nil
        }
    }

    init?(_ error: Error?) {
        guard let error else { return nil }
        let ns = error as NSError
        self.init(domain: ns.domain, code: ns.code)
    }

    /// For Diagnostics only.
    var code: String {
        switch self {
        case .removedByPendant: return "CBError 14 peerRemovedPairingInformation"
        case .encryptionTimedOut: return "CBError 15 encryptionTimedOut"
        case .tooManyDevices: return "CBError 16 tooManyLEPairedDevices"
        case .notAuthenticated: return "CBATTError 5 insufficientAuthentication"
        case .keyTooShort: return "CBATTError 12 insufficientEncryptionKeySize"
        case .notEncrypted: return "CBATTError 15 insufficientEncryption"
        }
    }
}

/// One recorder's unresolved pairing problem, saved with automatic sync's state so a background relaunch does not
/// start trying again. Cleared only when Keeper accepts an answer from that recorder.
struct KeeperPairingTrouble: Codable, Equatable {
    enum Retries: String, Codable {
        /// The normal schedule and retry delays.
        case usual
        /// One automatic attempt every `checkSpacing`.
        case lessOften
        /// None. Only a removed pairing does this: the iPhone still holds it, so trying again can't work.
        case stopped
    }

    /// Every problem but a removed pairing can be temporary, so one alone changes nothing. This many do, with no
    /// answer from the Pendant in between, each counted at least `spacing` after the last.
    /// iOS can retry a standing connection every few seconds; a short burst of those counts once.
    static let limit = 3
    static let spacing: TimeInterval = 5 * 60
    static let checkSpacing: TimeInterval = 6 * 3600
    /// How soon to look again when that attempt is due but can't start, such as while Bluetooth is off.
    static let blockedSpacing: TimeInterval = 60

    let recorder: UUID
    /// The latest one.
    private(set) var problem: KeeperPairingProblem
    let since: Date
    private(set) var latest: Date
    private(set) var occurrences = 0
    private var countedAt: Date?
    private(set) var retries = Retries.usual
    /// The last attempt to reach this recorder, whoever started it.
    private var lastTry: Date
    /// What the owner was alerted about. Each state alerts once until the Pendant answers.
    private(set) var alerted: Set<Retries> = []

    init(_ problem: KeeperPairingProblem, recorder: UUID, at date: Date) {
        self.recorder = recorder
        self.problem = problem
        since = date
        latest = date
        lastTry = date
        add(problem, at: date)
    }

    mutating func add(_ next: KeeperPairingProblem, at date: Date) {
        problem = next
        latest = date
        lastTry = date
        guard next != .removedByPendant else { retries = .stopped; return }
        // The iPhone no longer reports a removed pairing, so trying now and then can work again.
        if retries == .stopped { retries = .lessOften }
        if let countedAt, abs(date.timeIntervalSince(countedAt)) < Self.spacing { return }
        countedAt = date
        occurrences += 1
        if occurrences >= Self.limit { retries = .lessOften }
    }

    mutating func tried(at date: Date) { lastTry = date }

    /// True once for each state that limits automatic work.
    mutating func shouldAlert() -> Bool { limited && alerted.insert(retries).inserted }

    /// Automatic work no longer follows the normal schedule.
    var limited: Bool { retries != .usual }

    /// The next automatic attempt while Keeper tries less often. Due at once if the clock was set back, so a
    /// date that is now in the future can't hold it.
    func nextCheck(at now: Date) -> Date? {
        guard retries == .lessOften else { return nil }
        return now.timeIntervalSince(lastTry) < -Self.spacing ? now : lastTry.addingTimeInterval(Self.checkSpacing)
    }

    func holds(at now: Date) -> Bool {
        limited && (nextCheck(at: now).map { $0 > now } ?? true)
    }
}

/// Every recorder's unresolved problem. Choosing another Pendant neither shows this one's nor clears it.
struct KeeperPairingTroubles: Codable, Equatable {
    private var all: [KeeperPairingTrouble] = []
    var isEmpty: Bool { all.isEmpty }

    subscript(recorder: UUID?) -> KeeperPairingTrouble? {
        get { all.first { $0.recorder == recorder } }
        set {
            all.removeAll { $0.recorder == recorder }
            if let newValue { all.append(newValue) }
        }
    }

    init() {}

    /// Never throws. This is saved inside automatic sync's settings, and a value this build can't read must not
    /// take them with it. A problem that still exists is reported again by the next attempt.
    init(from decoder: Decoder) {
        all = (try? decoder.singleValueContainer().decode([KeeperPairingTrouble].self)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(all)
    }
}

/// What the owner sees in Pendant › Sync. Only what is known: no promise that a step works, and nothing that could
/// cost recordings or the pairing the Pendant may still hold.
struct KeeperPairingHelp: Equatable {
    /// What Keeper does next without the owner.
    enum Outlook: CaseIterable { case usual, lessOften, stopped, ownerOnly }

    let title: String
    let explanation: String
    let steps: [String]
    let warning: String

    static let report = "If it still doesn’t connect, send a diagnostic report from Pendant › Archive › Diagnostics."
    static let doNotReset = "Don’t factory-reset the Pendant. That may erase recordings that haven’t been copied yet. "
        + "Don’t delete Keeper."
    static let keepPaired = " Leave the Pendant in your iPhone’s Bluetooth list. It may not accept a new pairing."

    /// One line on Today. `other` as in `init`.
    static func notice(_ outlook: Outlook, other: Bool = false) -> String {
        let next: String
        switch outlook {
        case .usual: next = "Keeper will try again. "
        case .lessOften: next = "Keeper is trying less often. "
        case .stopped: next = "Keeper has stopped retrying. "
        case .ownerOnly: next = ""
        }
        return "Bluetooth pairing problem\(other ? " with a different Pendant" : ""). " + next + "Open Pendant › Sync for steps."
    }

    /// `other` is a problem with a recorder that isn't the selected Pendant. Keeper keeps only the selected one's
    /// name, so the owner can't be told which Bluetooth entry it is, and must not be sent to forget one.
    init(_ problem: KeeperPairingProblem, _ outlook: Outlook, other: Bool = false) {
        let reason: String
        let subject = other ? "A different Pendant" : "Your Pendant"
        let its = other ? "that Pendant" : "your Pendant"
        switch problem {
        case .removedByPendant:
            title = "\(subject) no longer has this iPhone’s pairing"
            reason = "The iPhone needs to pair with it again."
        case .encryptionTimedOut:
            title = "Bluetooth couldn’t secure the connection\(other ? " to a different Pendant" : "")"
            reason = "Setting up encryption with \(its) took too long."
        case .tooManyDevices:
            title = "Too many Bluetooth devices are paired"
            reason = "iOS reported this when Keeper tried to connect to \(its)."
        case .notAuthenticated:
            title = "\(subject) refused Keeper’s request"
            reason = "It said the Bluetooth connection isn’t authenticated."
        case .keyTooShort:
            title = "\(subject) refused Keeper’s request"
            reason = "It said the Bluetooth encryption key is too short."
        case .notEncrypted:
            title = "\(subject) refused Keeper’s request"
            reason = "It said the Bluetooth connection isn’t encrypted."
        }
        let about = other ? "This is a Pendant you used earlier, not the one selected now. Keeper still has unfinished work with it. " : ""
        let cause = about + reason
        switch outlook {
        case .usual: explanation = cause + " Keeper will keep trying. If this continues, try these steps."
        case .lessOften:
            explanation = cause + " Keeper is trying less often, about every 6 hours when iOS allows it. "
                + "Normal syncing resumes once \(its) answers."
        case .stopped:
            explanation = cause + " Keeper has stopped retrying. Automatic sync resumes once \(its) answers."
        case .ownerOnly: explanation = cause + " Keeper won’t sync again until you tap Sync now."
        }
        if other {
            steps = ["Move that Pendant closer to this iPhone.",
                     "Open iPhone Settings › Bluetooth. Turn Bluetooth off, then on.",
                     "Restart this iPhone.",
                     "Open Keeper near that Pendant and tap Sync now.",
                     Self.report]
            warning = "Don’t forget any Pendant in iPhone Settings if you can’t tell which one it is. "
                + "Don’t factory-reset either Pendant. That may erase recordings that haven’t been copied yet. Don’t delete Keeper."
        } else if problem == .removedByPendant {
            steps = ["Open iPhone Settings › Bluetooth. Tap the info button beside the Pendant, then Forget This Device.",
                     "Turn Bluetooth off, then on.",
                     "Open Keeper near the Pendant and tap Sync now. If a pairing request appears, accept it.",
                     Self.report]
            warning = Self.doNotReset
        } else {
            steps = ["Move the Pendant closer to this iPhone.",
                     "Open iPhone Settings › Bluetooth. Turn Bluetooth off, then on.",
                     "Restart this iPhone.",
                     "Open Keeper near the Pendant and tap Sync now.",
                     Self.report]
            warning = Self.doNotReset + Self.keepPaired
        }
    }
}

/// How the standing connection to the saved recorder became ready.
enum KeeperStandbyLink: Equatable {
    /// The standing connection failed or dropped with a pairing error. The radio keeps its connect request with iOS
    /// unless the engine releases it from this callback.
    case pairingFailed(KeeperPairingProblem)
    /// The link was already connected when standby was armed. Nothing changed in range.
    case adopted
    /// A pending standby connect completed.
    case connected
    /// A pending standby connect completed after this standby lost the link.
    case returned
}

/// The central's power state, as far as automatic sync needs it.
enum KeeperRadioPower: Equatable {
    case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn

    static let permissionOff = "Bluetooth permission is off for \(KeeperAppName.display). Turn it on in Settings › \(KeeperAppName.display)."
    static let off = "Bluetooth is off or unavailable."

    /// A settled state that no range change can fix. Unknown and resetting are transient.
    var problem: String? {
        switch self {
        case .unauthorized: return Self.permissionOff
        case .unsupported, .poweredOff: return Self.off
        case .unknown, .resetting, .poweredOn: return nil
        }
    }

    // A new central starts in .unknown and can report .resetting before .poweredOn.
    // The existing find deadline bounds this wait. Never wait through a loss on a live link.
    func canWaitForSearch(_ lookup: KeeperLookup, connecting: Bool) -> Bool {
        !connecting && lookup.wanted != nil && (self == .unknown || self == .resetting)
    }
}

/// A live search for the journal's recorder must skip the cache without becoming a chooser.
enum KeeperLookup: Equatable {
    case choose, saved(UUID), nearbyOriginal(UUID)

    var cachedID: UUID? {
        if case let .saved(id) = self { return id }
        return nil
    }

    var wanted: UUID? {
        if case let .nearbyOriginal(id) = self { return id }
        return cachedID
    }

    func requiresAdvertisedService(foreground: Bool) -> Bool {
        if case .nearbyOriginal = self { return !foreground }
        return true
    }
}

/// Only the presence of a signal is kept. Never record bystanders' identifiers or names.
enum KeeperSearchState {
    case waitingForBluetooth, scanning, heardOtherSignal, connecting

    var timeout: String {
        switch self {
        case .waitingForBluetooth: return "iPhone Bluetooth didn’t become ready to search."
        case .scanning: return "Keeper couldn’t find your original Pendant nearby. No Bluetooth signals reached this search."
        case .heardOtherSignal: return "Keeper heard other Bluetooth signals but couldn’t find your original Pendant nearby."
        case .connecting: return "The Pendant didn’t finish connecting."
        }
    }
}

/// A restored connection can already be connected or still be awaiting range.
enum KeeperLinkState { case disconnected, connecting, connected, disconnecting }
enum KeeperLinkAction {
    case ignore, drain, restartPending, connect, awaitConnection, adopt

    static func decide(recorder: UUID, wanted: UUID?, state: KeeperLinkState, fresh: Bool) -> Self {
        guard wanted == nil || wanted == recorder else { return .ignore }
        switch state {
        case .connected: return fresh ? .drain : .adopt
        case .connecting: return fresh ? .restartPending : .awaitConnection
        case .disconnected: return .connect
        case .disconnecting: return .drain
        }
    }
}

@MainActor
protocol KeeperRadio: AnyObject {
    var event: ((KeeperRadioEvent) -> Void)? { get set }
    /// Bluetooth is off, unauthorized or unsupported. A silent search then is not a recorder out of range.
    var unavailable: String? { get }
    func standby(_ id: UUID?, connected: @escaping (UUID, KeeperStandbyLink) -> Void)
    var searchForeground: Bool { get set }
    var searchState: KeeperSearchState { get }
    func find(_ lookup: KeeperLookup, fresh: Bool)
    func connect(_ id: UUID)
    func beginGeneration(_ generation: UUID)
    func writeClock(milliseconds: UInt64, register: (UInt32) -> Void) throws
    func write(_ command: KeeperCommand) throws -> UInt32
    func writeStorageFree(_ token: AckBoundary.Token) throws
    /// Drops every incomplete multipart message on this connection, so no fragment received before now can complete
    /// a later message, and reports each one dropped, including any the radio dropped itself when a link closed or a
    /// new one began since the last call. Complete messages already delivered are unaffected.
    @discardableResult func discardPartialMessages() -> [FragmentReassembler.Unfinished]
    /// The incomplete multipart messages, unchanged: those still open and those a closed link dropped that no
    /// `discardPartialMessages` has reported yet. Storage freeing proceeds only while this is empty.
    var unfinishedMessages: [FragmentReassembler.Unfinished] { get }
    /// Called while handling `.notified`: the radio does nothing more with that notification. The reassembler never
    /// sees it, so it neither completes nor poisons a group, and no message or error from it is delivered.
    func consumeCurrentNotification()
    func disconnect()
    /// Detach a closing central and its peripheral callbacks before starting a new search.
    func retire()
}

extension KeeperRadio {
    /// Called on every error path, just before the event that ends the connection.
    func reportPairing(_ error: Error?) {
        if let problem = KeeperPairingProblem(error) { event?(.pairing(problem)) }
    }

    /// Only an established, powered link needs a didDisconnect handshake. A cancelled
    /// connection attempt or an unavailable central may never deliver that callback.
    func closeLink(poweredOn: Bool, connecting: Bool, connected: Bool, reason: String? = nil,
                   cancelRequest: () -> Void, clear: () -> Void) {
        if poweredOn && (connecting || connected) { cancelRequest() }
        if poweredOn && connected { return }
        clear()
        event?(.disconnected(reason))
    }
}

/// Keeper submits archive operations in radio arrival order. Main-actor completions use the same order.
protocol ArchiveWork: Sendable {
    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void)
}

final class SerialArchiveWork: ArchiveWork {
    private let queue: DispatchQueue

    init(label: String = "PendantKeeper.archive", qos: DispatchQoS = .userInitiated) {
        queue = DispatchQueue(label: label, qos: qos)
    }

    @MainActor func submit<T: Sendable>(_ operation: @escaping @Sendable () throws -> T,
                                        then: @escaping @MainActor @Sendable (Result<T, Error>) -> Void) {
        queue.async {
            let result = Result(catching: operation)
            DispatchQueue.main.async { then(result) }
        }
    }
}

protocol KeeperFilePolicy: Sendable {
    var journalProtection: Data.WritingOptions { get }
    func excludeFromBackup(_ directory: URL) throws
}

@MainActor protocol KeeperBackgroundTask: AnyObject {
    var remainingBackgroundTime: TimeInterval? { get }
    func begin(expiration: @escaping @MainActor () -> Void)
    func end()
}

/// A charging task may yield its background assertion after cancellation even if
/// recognition is slow to unwind. Its initial archive access must have ended first.
@MainActor
final class ChargingExpiration {
    private var archiveReadFinished = false
    private var graceElapsed = false
    private var finish: (() -> Void)?

    init(finish: @escaping () -> Void) { self.finish = finish }

    func finishedReadingArchive() { archiveReadFinished = true; finishIfReady() }
    func endedGracePeriod() { graceElapsed = true; finishIfReady() }

    private func finishIfReady() {
        guard archiveReadFinished, graceElapsed, let finish else { return }
        self.finish = nil
        finish()
    }
}

/// Generates a plain-text, privacy-safe diagnostic bundle (no audio, transcripts, AI notes, or raw page bytes)
/// that the owner can save or share from **Archive → Diagnostics**.
enum KeeperDiagnosticReport {
    struct DeviceSnapshot: Sendable {
        let iosVersion: String
        let deviceModel: String
        let lowPowerMode: Bool
        let protectedDataAvailable: Bool
        let idleTimerDisabled: Bool
        let freeSpaceBytes: Int64?
    }

    @MainActor
    static func build(engine: SyncEngine,
                      buildInfo: KeeperBuildInfo = .current,
                      device: DeviceSnapshot? = nil,
                      automationProblem: String? = nil,
                      audioCoverage: [String: String] = [:],
                      now: Date = Date()) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withTimeZone]
        func ts(_ date: Date) -> String { iso.string(from: date) }

        var lines: [String] = []
        lines.append("=== Pendant Keeper Diagnostic Report ===")
        lines.append("Generated: \(ts(now))")
        lines.append("Build: \(buildInfo.summaryLine)")
        if let built = buildInfo.builtLabel() { lines.append("Built: \(built)") }
        if let device {
            lines.append("iOS: \(device.iosVersion)")
            lines.append("Model: \(device.deviceModel)")
            lines.append("Low Power Mode: \(device.lowPowerMode)")
            lines.append("Protected Data Available: \(device.protectedDataAvailable)")
            lines.append("Idle Timer Disabled: \(device.idleTimerDisabled)")
            if let free = device.freeSpaceBytes {
                let gb = String(format: "%.2f GB", Double(free) / 1_073_741_824.0)
                lines.append("iPhone Free Space: \(gb) (\(free) bytes)")
            }
        }

        lines.append("")
        lines.append("--- Engine & Archive State ---")
        lines.append("Phase: \(engine.phase)")
        lines.append("Message: \(engine.message)")
        lines.append("Archive summary state: \(engine.summary.state)")
        lines.append("Archive live state: \(engine.library.map { String(describing: $0.state) } ?? "nil")")
        lines.append("Archive indexed: \(engine.library.map { String($0.indexed) } ?? "nil")")
        lines.append("archiveOpening: \(engine.archiveOpening), recoveringArchive: \(engine.recoveringArchive), exporting: \(engine.exporting)")
        let dates = engine.recordingDates
        let status = dates.complete ? "complete" : engine.recordingUpdatePause.map { "paused (\($0))" } ?? "running"
        lines.append("Recording dates: \(dates.done)/\(dates.total) pages, \(status), last error: \(engine.lastRecordingUpdateError ?? "none")")
        if let exp = engine.exportProgress {
            lines.append("exportProgress: \(exp.stage) (\(exp.completed)/\(exp.total))")
        }
        lines.append("ioFaulted: \(engine.ioFaulted), archivePausedUnlocked: \(engine.archivePausedUnlocked), diskFull: \(engine.diskFull), recoveryNeeded: \(engine.recoveryNeeded)")
        lines.append("canSync: \(engine.canSync), canFreeArchivedBacklog: \(engine.canFreeArchivedBacklog)")
        lines.append("autoFreeAfterSync: \(engine.autoFreeAfterSync), storageTrialPassed: \(engine.storageTrialPassed), storagePending: \(engine.storagePending), ownerWantsStorageFreeing: \(engine.ownerWantsStorageFreeing)")
        if let state = engine.automation?.state {
            lines.append("Automatic sync: enabled=\(state.enabled) lastAutomatic=\(state.lastAutomatic.map(ts) ?? "none") lastCheck=\(state.lastCheck.map(ts) ?? "none") failures=\(state.failures) retryAt=\(state.retryAt.map(ts) ?? "none") next=\(engine.automaticExpectation)")
            lines.append("Last background sync: \(engine.automation?.lastBackgroundSync(for: engine.pendant?.id).map(ts) ?? "none")")
            for event in state.backgroundEvents ?? [] {
                lines.append("  \(ts(event.date)) [background] \(event.detail)")
            }
        }
        if let trouble = engine.pairingTrouble {
            lines.append("Bluetooth pairing problem: \(trouble.problem.code) since=\(ts(trouble.since)) latest=\(ts(trouble.latest)) occurrences=\(trouble.occurrences) automaticRetries=\(trouble.retries.rawValue)")
        } else {
            lines.append("Bluetooth pairing problem: none")
        }
        if engine.archiveOpening && engine.library == nil {
            lines.append("Archive counts unavailable while opening the archive.")
        } else {
            lines.append("Pages archived: \(engine.summary.pages), Days covered: \(engine.summary.days.count), Sessions: \(engine.summary.sessions)")
        }
        lines.append("Evidence counts: unverified=\(engine.summary.unverifiedFiles), conflicts=\(engine.summary.conflictFiles), quarantine=\(engine.summary.quarantinedFiles), pending=\(engine.summary.recoveredPendingFiles)")
        if let v = engine.libraryProblem { lines.append("libraryProblem: \(v)") }
        if let v = engine.journalProblem { lines.append("journalProblem: \(v)") }
        if let v = engine.diagnosticsProblem { lines.append("diagnosticsProblem: \(v)") }
        if let v = automationProblem { lines.append("automationProblem: \(v)") }
        if let reading = engine.recordingAtCheck {
            lines.append("Recording mode at check: \(reading.label) at \(ts(reading.observed))")
        }
        if let v = engine.storageFreeingNotice { lines.append("storageFreeingNotice: \(v)") }
        if let v = engine.storageFreeingAlert { lines.append("storageFreeingAlert: \(v)") }
        if let v = engine.maintenanceProblem { lines.append("maintenanceProblem: \(v)") }
        if let v = engine.exportMessage { lines.append("exportMessage: \(v)") }
        if let detail = engine.lastFaultDetail ?? engine.library?.archive.lastFaultDetail {
            lines.append("Archive lastFaultDetail: \(detail)")
        }
        if let root = engine.library?.root {
            lines.append("Archive root: \(root.path)")
            let faultFile = root.appendingPathComponent(".fault")
            if let data = try? Data(contentsOf: faultFile), !data.isEmpty {
                let text = String(decoding: data.prefix(1024), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("Archive .fault marker: \(text)")
            }
            lines.append("")
            lines.append("--- Archive Directory Inventory (names & counts only) ---")
            for folder in ["recovery/faults", "recovery/pending", "recovery/ledger", "conflicts", "quarantine", "unverified", "storage-freeing", "windows"] {
                let url = root.appendingPathComponent(folder)
                if let items = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
                    let sorted = items.sorted()
                    let preview = sorted.prefix(25).joined(separator: ", ")
                    let suffix = sorted.count > 25 ? " ... (+\(sorted.count - 25) more)" : ""
                    lines.append("\(folder) (\(sorted.count)): \(preview)\(suffix)")
                } else {
                    lines.append("\(folder): absent")
                }
            }
            if let library = engine.library, engine.summary.unverifiedFiles > 0 {
                let review = library.reviewEvidenceSummary(limit: 120)
                if !review.groups.isEmpty {
                    lines.append("")
                    lines.append("--- Unverified Page Breakdown (sampled \(review.sampledUnverified) of \(review.unverifiedCount), structure only) ---")
                    for group in review.groups.prefix(15) {
                        let sampleText = group.sampleIndices.isEmpty ? "" : " [pages: \(group.sampleIndices.map(String.init).joined(separator: ", "))]"
                        lines.append("  \(group.count)x \(group.reason)\(sampleText)")
                    }
                }
            }
        }
        if !engine.summary.days.isEmpty {
            lines.append("")
            lines.append("--- Recent Archive Days ---")
            for day in engine.summary.days.suffix(30) {
                lines.append("\(day.day): \(day.pages) pages")
                if let coverage = audioCoverage[day.day] {
                    lines.append("  Recording index: \(coverage)")
                }
            }
        }

        lines.append("")
        lines.append("--- Selected Pendant & Sync Journal ---")
        if let pendant = engine.pendant {
            lines.append("Pendant: \(pendant.name) (\(pendant.id.uuidString))")
        } else {
            lines.append("Pendant: none")
        }
        lines.append("Journal path: \(engine.journalURL.path)")
        if let active = engine.journal.active {
            let win = active.window.map { "\($0.oldest)-\($0.newest) session=\($0.session) free=\($0.freePages)/\($0.totalPages)" } ?? "nil"
            lines.append("Active record: origin=\(active.origin?.rawValue ?? "unknown") id=\(active.id.uuidString) started=\(ts(active.started)) batchMayBeActive=\(active.batchMayBeActive) startConfirmed=\(String(describing: active.startConfirmed)) held=\(active.held) holdLocked=\(String(describing: active.holdLocked)) window=\(win)")
        } else {
            lines.append("Active record: none")
        }
        if let lock = engine.journal.storageLockPending {
            lines.append("Journal storageLockPending: \(lock)")
        }
        if !engine.outstanding.isEmpty {
            lines.append("Outstanding windows (\(engine.outstanding.count)):")
            for item in engine.outstanding {
                let gaps = item.gaps.map(\.label).joined(separator: ", ")
                lines.append("  \(item.peripheral.uuidString) session=\(item.window.session) [\(item.window.oldest)-\(item.window.newest)] gaps=[\(gaps)]")
            }
        }
        lines.append("Recent journal events (last \(min(30, engine.journal.events.count)) of \(engine.journal.events.count)):")
        for event in engine.journal.events.suffix(30) {
            let req = event.requestID.map { " req=\($0)" } ?? ""
            let detail = event.detail.map { " detail=\($0)" } ?? ""
            lines.append("  \(ts(event.date)) \(event.action.rawValue)\(req)\(detail)")
        }
        lines.append("Recent sync outcomes (last \(min(20, engine.journal.history.count)) of \(engine.journal.history.count)):")
        for outcome in engine.journal.history.suffix(20) {
            let win = outcome.window.map { "[\($0.oldest)-\($0.newest) s=\($0.session) free=\($0.freePages)/\($0.totalPages)]" } ?? "no-window"
            lines.append("  \(ts(outcome.started)) -> \(ts(outcome.finished)) \(outcome.result.rawValue) \(win) origin=\(outcome.origin?.rawValue ?? "unknown") outsideWindow=\(outcome.outsideWindow) confirmedGrowth=\(outcome.confirmedRecordingGrowth.map { String($0) } ?? "unknown") rx=\(outcome.received) new=\(outcome.newPages) replay=\(outcome.replayed) missing=\(outcome.missing) unverified=\(outcome.unverified) conflicts=\(outcome.conflicts) note=\(outcome.note)")
        }

        lines.append("")
        let btEvents = engine.diagnostics.bluetoothEvents ?? []
        lines.append("--- Bluetooth & Sync Events (\(btEvents.count)) ---")
        for event in btEvents {
            let pages = (event.received != nil && event.total != nil) ? " \(event.received!)/\(event.total!)" : ""
            lines.append("  \(ts(event.date)) [\(event.phase)\(pages)] \(event.detail)")
        }

        lines.append("")
        lines.append("--- Refused Status Replies (\(engine.diagnostics.statusRejections.count)) ---")
        for event in engine.diagnostics.statusRejections {
            let req = event.requestID.map { " req=\($0)" } ?? ""
            lines.append("  \(ts(event.date)) [\(event.phase.rawValue)\(req)] \(event.diagnosis) | \(event.payload.compact)")
        }

        lines.append("")
        lines.append("--- Storage Freeing Notices (\(engine.diagnostics.storageFreeing.count)) ---")
        for notice in engine.diagnostics.storageFreeing {
            lines.append("  \(ts(notice.first))..\(ts(notice.last)) (x\(notice.repeats)) \(notice.detail)")
        }

        lines.append("")
        lines.append("=== End of Report ===")
        return lines.joined(separator: "\n") + "\n"
    }

    static func writeFile(_ text: String, in documents: URL, now: Date = Date()) throws -> URL {
        let exports = documents.appending(path: "Exports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var folder = exports
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        #endif

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let stamp = formatter.string(from: now)

        var attempt = 1
        while true {
            let suffix = attempt == 1 ? "" : "-\(attempt)"
            let file = exports.appending(path: "Pendant-Keeper-Diagnostics-\(stamp)\(suffix).txt")
            if !FileManager.default.fileExists(atPath: file.path) {
                try Data(text.utf8).write(to: file, options: [.atomic])
                return file
            }
            attempt += 1
        }
    }
}
