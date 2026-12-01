import Foundation
import Observation

struct ProbeAdvertisement: Codable, Equatable {
    let localName: String?
    let serviceUUIDs: [String]
    let overflowServiceUUIDs: [String]
    let solicitedServiceUUIDs: [String]
    let manufacturerDataHex: String?
    let serviceDataHex: [String: String]
    let transmitPower: Int?
    let isConnectable: Bool?
    let rssi: Int
}

struct ProbeCandidate: Identifiable, Equatable {
    enum Route: String, Codable {
        case alreadyConnected
        case advertisement
    }

    let id: UUID
    let name: String?
    let route: Route
    let advertisement: ProbeAdvertisement?
}

struct ProbeMetadata: Codable, Equatable {
    var services: [String] = []
    var batteryPercent: Int?
    var firmwareRevision: String?
    var notes: [String] = []

    var hasPendantService: Bool { services.contains(ProbeGATT.pendantService) }
}

struct ProbeReport: Codable, Equatable {
    enum Outcome: String, Codable {
        case passed, partial, failed, stopped
    }

    let startedAt: Date
    let finishedAt: Date
    let outcome: Outcome
    let route: ProbeCandidate.Route?
    let advertisement: ProbeAdvertisement?
    let metadata: ProbeMetadata?
    let disconnectConfirmed: Bool?
    let reason: String?

    func usbReportData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    func saveUSBReport(in documents: URL) throws -> URL {
        var directory = documents.appendingPathComponent("Probe Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try directory.setResourceValues(resourceValues)
        directory.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        guard try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Could not verify backup exclusion for Probe Reports."])
        }

        let name = "M2-probe-\(UUID().uuidString).json"
        let destination = directory.appendingPathComponent(name)
        try usbReportData().write(to: destination, options: [.atomic, .completeFileProtection])
        return destination
    }
}

enum ProbeRadioEvent {
    case ready
    case discovered(ProbeCandidate)
    case readProgress(ProbeMetadata)
    case readsFinished(ProbeMetadata)
    case failure(String)
    case disconnected(error: String?)
}

@MainActor
protocol ProbeRadio: AnyObject {
    var onEvent: ((ProbeRadioEvent) -> Void)? { get set }
    func start()
    func connectedCandidates() -> [ProbeCandidate]
    func scan()
    func stopScan()
    func connect(to id: UUID)
    func disconnect()
    func shutdown()
}

@MainActor
@Observable
final class ProbeSession {
    enum Phase: Equatable {
        case idle, starting, scanning, choosing, reading, disconnecting, finished
    }

    private(set) var phase: Phase = .idle
    private(set) var candidates: [ProbeCandidate] = []
    private(set) var report: ProbeReport?
    var archiveAndSyncVerified = false
    var approved = false

    private let makeRadio: () -> any ProbeRadio
    private let scanTimeout: Duration
    private let connectionTimeout: Duration
    private let disconnectTimeout: Duration
    private var radio: (any ProbeRadio)?
    private var attempt: UUID?
    private var deadline: Task<Void, Never>?
    private var startedAt = Date()
    private var selected: ProbeCandidate?
    private var metadata: ProbeMetadata?
    private var pendingOutcome: ProbeReport.Outcome = .failed
    private var pendingReason: String?

    init(makeRadio: @escaping () -> any ProbeRadio,
         scanTimeout: Duration = .seconds(30),
         connectionTimeout: Duration = .seconds(15),
         disconnectTimeout: Duration = .seconds(5)) {
        self.makeRadio = makeRadio
        self.scanTimeout = scanTimeout
        self.connectionTimeout = connectionTimeout
        self.disconnectTimeout = disconnectTimeout
    }

    var isActive: Bool { phase != .idle && phase != .finished }
    var canStart: Bool { !isActive && archiveAndSyncVerified && approved }

    func start() {
        guard canStart else { return }
        archiveAndSyncVerified = false
        approved = false
        candidates = []
        selected = nil
        report = nil
        metadata = nil
        startedAt = Date()
        let id = UUID()
        attempt = id
        phase = .starting
        let radio = makeRadio()
        self.radio = radio
        radio.onEvent = { [weak self] event in
            guard let self, self.attempt == id else { return }
            self.receive(event)
        }
        armDeadline(.seconds(30)) { $0.finish(.failed, reason: "Bluetooth did not become ready.") }
        radio.start()
    }

    func choose(_ id: UUID) {
        guard phase == .choosing || phase == .scanning,
              let candidate = candidates.first(where: { $0.id == id }) else { return }
        radio?.stopScan()
        selected = candidate
        phase = .reading
        armDeadline(connectionTimeout) {
            $0.disconnect(.failed, reason: "The connection or metadata reads timed out.")
        }
        radio?.connect(to: id)
    }

    func stop() {
        guard isActive else { return }
        if phase == .reading {
            disconnect(.stopped, reason: "Stopped by the operator.")
        } else if phase != .disconnecting {
            finish(.stopped, reason: "Stopped by the operator.")
        }
    }

    private func receive(_ event: ProbeRadioEvent) {
        switch event {
        case .ready where phase == .starting:
            candidates = radio?.connectedCandidates() ?? []
            if candidates.isEmpty {
                phase = .scanning
                armDeadline(scanTimeout) { session in
                    session.radio?.stopScan()
                    if session.candidates.isEmpty {
                        session.finish(.failed, reason: "The scan found no matching Pendant.")
                    } else {
                        session.phase = .choosing
                    }
                }
                radio?.scan()
            } else {
                deadline?.cancel()
                phase = .choosing
            }
        case .discovered(let candidate) where phase == .scanning:
            if !candidates.contains(where: { $0.id == candidate.id }) {
                candidates.append(candidate)
            }
        case .readProgress(let metadata) where phase == .reading:
            self.metadata = metadata
        case .readsFinished(let metadata) where phase == .reading:
            self.metadata = metadata
            guard metadata.hasPendantService else {
                disconnect(.failed, reason: "The selected device did not expose the Pendant service.")
                return
            }
            let complete = metadata.batteryPercent != nil && metadata.firmwareRevision != nil
            disconnect(complete ? .passed : .partial, reason: nil)
        case .failure(let reason) where phase == .reading:
            disconnect(.failed, reason: reason)
        case .failure(let reason) where phase == .disconnecting:
            finishWithUnconfirmedDisconnect(reason)
        case .failure(let reason):
            finish(.failed, reason: reason)
        case .disconnected(let error) where phase == .disconnecting:
            if let error {
                let reasons = [pendingReason, error].compactMap { $0 }.joined(separator: " ")
                finish(pendingOutcome == .stopped ? .stopped : .failed, reason: reasons, disconnectConfirmed: true)
            } else {
                finish(pendingOutcome, reason: pendingReason, disconnectConfirmed: true)
            }
        case .disconnected(let error) where phase == .reading:
            finish(.failed, reason: error ?? "The connection ended before the reads completed.", disconnectConfirmed: true)
        default:
            break
        }
    }

    private func disconnect(_ outcome: ProbeReport.Outcome, reason: String?) {
        phase = .disconnecting
        pendingOutcome = outcome
        pendingReason = reason
        armDeadline(disconnectTimeout) {
            $0.finishWithUnconfirmedDisconnect("Disconnect could not be confirmed.")
        }
        radio?.disconnect()
    }

    private func finishWithUnconfirmedDisconnect(_ reason: String) {
        let reasons = [pendingReason, reason].compactMap { $0 }.joined(separator: " ")
        finish(pendingOutcome == .passed ? .partial : pendingOutcome, reason: reasons, disconnectConfirmed: false)
    }

    private func finish(_ outcome: ProbeReport.Outcome, reason: String?, disconnectConfirmed: Bool? = nil) {
        deadline?.cancel()
        attempt = nil
        radio?.onEvent = nil
        radio?.shutdown()
        radio = nil
        report = ProbeReport(startedAt: startedAt, finishedAt: Date(), outcome: outcome,
                             route: selected?.route, advertisement: selected?.advertisement,
                             metadata: metadata, disconnectConfirmed: disconnectConfirmed, reason: reason)
        phase = .finished
    }

    private func armDeadline(_ duration: Duration, action: @escaping (ProbeSession) -> Void) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            action(self)
        }
    }
}
