import XCTest
@testable import PendantProbe

@MainActor
final class ProbeSessionTests: XCTestCase {
    func testRadioDoesNotStartWithoutBothConfirmations() {
        let radio = TestRadio()
        let session = ProbeSession(makeRadio: { radio })
        attemptStart(session, archiveAndSyncVerified: false, approved: true)
        attemptStart(session, archiveAndSyncVerified: true, approved: false)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.stopButtonEnabled)
        session.scenePhaseChanged(.background)
        XCTAssertNil(session.report)
        XCTAssertEqual(radio.calls, [])
    }

    func testEachTrialConsumesBothConfirmations() {
        let radio = TestRadio()
        let session = start(radio)
        XCTAssertFalse(session.archiveAndSyncVerified)
        XCTAssertFalse(session.approved)
        session.stop()

        session.approved = true
        XCTAssertFalse(session.canStart)
        session.start()
        XCTAssertEqual(radio.calls, [.start, .shutdown])

        session.archiveAndSyncVerified = true
        XCTAssertTrue(session.canStart)
        session.start()
        XCTAssertEqual(radio.calls, [.start, .shutdown, .start])
        XCTAssertFalse(session.archiveAndSyncVerified)
        XCTAssertFalse(session.approved)
    }

    func testConnectedCandidatesRequireExplicitSelectionAndDisconnectConfirmation() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate, makeCandidate(route: .alreadyConnected)])
        let session = start(radio)
        radio.emit(.ready)
        XCTAssertEqual(session.phase, .choosing)
        XCTAssertEqual(radio.calls, [.start, .retrieve])
        session.choose(UUID())
        XCTAssertEqual(radio.calls, [.start, .retrieve])
        session.choose(candidate.id)
        XCTAssertEqual(radio.calls, [.start, .retrieve, .stopScan, .connect(candidate.id)])

        let metadata = ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 74, firmwareRevision: "1.1.20")
        radio.emit(.readsFinished(metadata))
        XCTAssertEqual(session.phase, .disconnecting)
        XCTAssertNil(session.report)
        XCTAssertEqual(radio.calls.last, .disconnect)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .passed)
        XCTAssertEqual(session.report?.route, .alreadyConnected)
        XCTAssertEqual(session.report?.metadata, metadata)
        XCTAssertEqual(session.report?.disconnectConfirmed, true)
        XCTAssertEqual(radio.calls.last, .shutdown)
    }

    func testScanFallbackDeduplicatesAndReportsPartialMetadata() {
        let radio = TestRadio()
        let session = start(radio)
        radio.emit(.ready)
        XCTAssertEqual(radio.calls, [.start, .retrieve, .scan])

        let advertisement = ProbeAdvertisement(localName: "Synthetic", serviceUUIDs: [ProbeGATT.pendantService],
                                               overflowServiceUUIDs: [], solicitedServiceUUIDs: [],
                                               manufacturerDataHex: nil, serviceDataHex: [:], transmitPower: nil,
                                               isConnectable: true, rssi: -42)
        let candidate = ProbeCandidate(id: UUID(), name: "Synthetic", route: .advertisement, advertisement: advertisement)
        radio.emit(.discovered(candidate))
        radio.emit(.discovered(candidate))
        XCTAssertEqual(session.candidates, [candidate])
        session.choose(candidate.id)
        radio.emit(.readsFinished(ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 0,
                                                notes: ["Firmware revision was absent."])))
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .partial)
        XCTAssertEqual(session.report?.advertisement, advertisement)
        XCTAssertEqual(session.report?.metadata?.batteryPercent, 0)
    }

    func testScanTimeoutDoesNotConnectAutomatically() async throws {
        let radio = TestRadio()
        let session = ProbeSession(makeRadio: { radio }, scanTimeout: .milliseconds(1))
        attemptStart(session)
        radio.emit(.ready)
        try await wait(for: .finished, in: session)
        XCTAssertEqual(radio.calls, [.start, .retrieve, .scan, .stopScan, .shutdown])
        XCTAssertEqual(session.report?.outcome, .failed)
    }

    func testCompletedDiscoveryWithoutPendantServiceFailsAndRetainsServiceList() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        let discovered = ProbeMetadata(services: ["180F", "180A"])
        radio.emit(.readsFinished(discovered))
        XCTAssertEqual(radio.calls.last, .disconnect)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.metadata, discovered)
        XCTAssertEqual(session.report?.outcome, .failed)
        XCTAssertEqual(session.report?.reason, "The selected device did not expose the Pendant service.")
        XCTAssertEqual(session.report?.disconnectConfirmed, true)
    }

    func testScanTimeoutPreservesDiscoveredCandidateForSelection() async throws {
        let radio = TestRadio()
        let session = ProbeSession(makeRadio: { radio }, scanTimeout: .milliseconds(1))
        attemptStart(session)
        radio.emit(.ready)
        let candidate = makeCandidate(route: .advertisement)
        radio.emit(.discovered(candidate))
        try await wait(for: .choosing, in: session)
        XCTAssertEqual(session.candidates, [candidate])
        XCTAssertEqual(radio.calls.last, .stopScan)
        session.stop()
    }

    func testStopDisconnectsAndIgnoresLateMetadata() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        let oldCallback = radio.onEvent
        session.stop()
        radio.emit(.readsFinished(ProbeMetadata(batteryPercent: 15, firmwareRevision: "ignored")))
        XCTAssertEqual(radio.calls.last, .disconnect)
        radio.emit(.disconnected(error: nil))
        oldCallback?(.ready)
        XCTAssertEqual(session.report?.outcome, .stopped)
        XCTAssertNil(session.report?.metadata)
        XCTAssertEqual(radio.calls.last, .shutdown)
    }

    func testStopDuringDisconnectWaitsForConfirmationAndReportsStopped() {
        assertStopDuringDisconnect { $0.stop() }
    }

    func testStopButtonRemainsAvailableDuringDisconnect() {
        assertStopDuringDisconnect { session in
            XCTAssertTrue(session.stopButtonEnabled)
            session.stop()
        }
    }

    func testScenePhaseBackgroundDuringDisconnectReportsStoppedAfterConfirmation() {
        assertStopDuringDisconnect { $0.scenePhaseChanged(.background) }
    }

    func testStopDuringPendingStopAppendsOperatorReason() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)

        session.stop()
        XCTAssertEqual(session.phase, .disconnecting)
        session.scenePhaseChanged(.background)
        XCTAssertEqual(radio.calls.filter { $0 == .disconnect }.count, 1)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .stopped)
        XCTAssertEqual(session.report?.reason, "Stopped by the operator. Stopped by the operator.")
    }

    func testActiveAndInactiveScenePhasesDoNotStopDisconnect() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        let metadata = ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 99,
                                     firmwareRevision: "fixture")
        radio.emit(.readsFinished(metadata))
        XCTAssertEqual(session.phase, .disconnecting)

        session.scenePhaseChanged(.inactive)
        session.scenePhaseChanged(.active)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .passed)
        XCTAssertNil(session.report?.reason)
    }

    private func assertStopDuringDisconnect(_ stop: (ProbeSession) -> Void,
                                            file: StaticString = #filePath, line: UInt = #line) {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        let metadata = ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 99,
                                     firmwareRevision: "fixture")
        radio.emit(.readsFinished(metadata))
        XCTAssertEqual(session.phase, .disconnecting, file: file, line: line)

        stop(session)
        XCTAssertEqual(session.phase, .disconnecting, file: file, line: line)
        XCTAssertNil(session.report, file: file, line: line)
        XCTAssertEqual(radio.calls.filter { $0 == .disconnect }.count, 1, file: file, line: line)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .stopped, file: file, line: line)
        XCTAssertFalse(session.stopButtonEnabled, file: file, line: line)
        XCTAssertEqual(session.report?.metadata, metadata, file: file, line: line)
        XCTAssertEqual(session.report?.disconnectConfirmed, true, file: file, line: line)
        XCTAssertEqual(session.report?.reason, "Stopped by the operator.", file: file, line: line)
    }

    func testReadFailureDisconnectsAndDoesNotRetry() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        radio.emit(.failure("Bluetooth authentication failed."))
        XCTAssertEqual(radio.calls.last, .disconnect)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .failed)
        XCTAssertEqual(session.report?.reason, "Bluetooth authentication failed.")
        XCTAssertEqual(radio.calls, [.start, .retrieve, .stopScan, .connect(candidate.id), .disconnect, .shutdown])
    }

    func testStopDuringDisconnectPreservesReadFailure() {
        assertReadFailureSurvivesDisconnect { $0.stop() }
    }

    func testBackgroundingDuringDisconnectPreservesReadFailure() {
        assertReadFailureSurvivesDisconnect { $0.scenePhaseChanged(.background) }
    }

    private func assertReadFailureSurvivesDisconnect(_ stop: (ProbeSession) -> Void,
                                                     file: StaticString = #filePath, line: UInt = #line) {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        radio.emit(.failure("Firmware read failed."))
        XCTAssertEqual(session.phase, .disconnecting, file: file, line: line)

        stop(session)
        XCTAssertNil(session.report, file: file, line: line)
        XCTAssertEqual(radio.calls.filter { $0 == .disconnect }.count, 1, file: file, line: line)
        radio.emit(.disconnected(error: nil))
        XCTAssertEqual(session.report?.outcome, .failed, file: file, line: line)
        XCTAssertEqual(session.report?.disconnectConfirmed, true, file: file, line: line)
        XCTAssertEqual(session.report?.reason, "Firmware read failed. Stopped by the operator.", file: file, line: line)
    }

    func testDisconnectFailurePreservesReadErrorAndObservedMetadata() throws {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        let observed = ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 55)
        radio.emit(.readProgress(observed))
        radio.emit(.failure("Firmware read failed."))
        radio.emit(.failure("Bluetooth is off."))
        let report = try XCTUnwrap(session.report)
        XCTAssertEqual(report.outcome, .failed)
        XCTAssertEqual(report.metadata, observed)
        XCTAssertEqual(report.disconnectConfirmed, false)
        XCTAssertEqual(report.reason, "Firmware read failed. Bluetooth is off.")
    }

    func testCoreBluetoothDisconnectErrorAfterCancelFailsAndConfirmsLocalDisconnect() throws {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        let observed = ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 55,
                                     firmwareRevision: "fixture")
        radio.emit(.readsFinished(observed))
        XCTAssertEqual(session.phase, .disconnecting)
        XCTAssertEqual(radio.calls.last, .disconnect)
        XCTAssertNil(session.report)

        let message = "Synthetic disconnect error"
        radio.coreBluetoothDidDisconnect(error: NSError(domain: "Synthetic", code: 1,
                                                       userInfo: [NSLocalizedDescriptionKey: message]))
        let report = try XCTUnwrap(session.report)
        XCTAssertEqual(report.outcome, .failed)
        XCTAssertEqual(report.metadata, observed)
        XCTAssertEqual(report.disconnectConfirmed, true)
        XCTAssertEqual(report.reason, message)
        XCTAssertEqual(radio.calls.last, .shutdown)
    }

    func testReadTimeoutExportsOnlyMetadataReceivedBeforeDisconnect() async throws {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = ProbeSession(makeRadio: { radio }, connectionTimeout: .milliseconds(10))
        attemptStart(session)
        radio.emit(.ready)
        session.choose(candidate.id)
        let observed = ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 74)
        radio.emit(.readProgress(observed))
        XCTAssertEqual(session.phase, .reading)

        try await wait(for: .disconnecting, in: session)
        var late = observed
        late.firmwareRevision = "late"
        radio.emit(.readProgress(late))
        radio.emit(.readsFinished(late))
        radio.emit(.disconnected(error: nil))
        let report = try XCTUnwrap(session.report)
        XCTAssertEqual(report.outcome, .failed)
        XCTAssertEqual(report.disconnectConfirmed, true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exported = try decoder.decode(ProbeReport.self, from: report.usbReportData())
        XCTAssertEqual(exported.metadata, observed)
    }

    func testMissingDisconnectConfirmationIsPartial() async throws {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = ProbeSession(makeRadio: { radio }, disconnectTimeout: .milliseconds(1))
        attemptStart(session)
        radio.emit(.ready)
        session.choose(candidate.id)
        radio.emit(.readsFinished(ProbeMetadata(services: [ProbeGATT.pendantService],
                                                batteryPercent: 12, firmwareRevision: "fixture")))
        try await wait(for: .finished, in: session)
        XCTAssertEqual(session.report?.outcome, .partial)
        XCTAssertEqual(session.report?.disconnectConfirmed, false)
        XCTAssertEqual(radio.calls.last, .shutdown)
    }

    func testMalformedReadValuesAreNotTreatedAsMetadata() {
        for malformed: Data? in [nil, Data(), Data([101]), Data([1, 2]), Data([50, 0])] {
            var metadata = ProbeMetadata()
            ProbeGATT.Reading.battery.record(malformed, in: &metadata)
            XCTAssertNil(metadata.batteryPercent)
            XCTAssertEqual(metadata.notes.count, 1)
        }
        for malformed: Data? in [nil, Data([0xff]), Data([0]), Data(" ".utf8), Data("1\u{0}.20".utf8)] {
            var metadata = ProbeMetadata()
            ProbeGATT.Reading.firmware.record(malformed, in: &metadata)
            XCTAssertNil(metadata.firmwareRevision)
            XCTAssertEqual(metadata.notes.count, 1)
        }
        var metadata = ProbeMetadata()
        ProbeGATT.Reading.battery.record(Data([100]), in: &metadata)
        ProbeGATT.Reading.firmware.record(Data("1.1.20".utf8), in: &metadata)
        XCTAssertEqual(metadata.batteryPercent, 100)
        XCTAssertEqual(metadata.firmwareRevision, "1.1.20")
        XCTAssertEqual(metadata.notes, [])
    }

    func testAdapterSkipsFirmwareReadWhenDeviceInformationIsAbsent() {
        let services = [ProbeGATT.pendantService, "180F"]
        var metadata = ProbeMetadata(services: services)
        let reads = ProbeBluetooth.planMetadataReads(in: services, metadata: &metadata, matchesService: ==)
        XCTAssertEqual(reads.map(\.0), [.battery])
        XCTAssertEqual(reads.map(\.1), ["180F"])
        XCTAssertNil(metadata.firmwareRevision)
        XCTAssertEqual(metadata.notes, ["Firmware revision service was absent."])
    }

    func testUSBReportRoundTripsSelectedEvidence() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let report = ProbeReport(startedAt: date, finishedAt: date, outcome: .passed,
                                 route: .alreadyConnected, advertisement: nil,
                                 metadata: ProbeMetadata(services: [ProbeGATT.pendantService], batteryPercent: 50,
                                                         firmwareRevision: "fixture"),
                                 disconnectConfirmed: true, reason: nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(ProbeReport.self, from: report.usbReportData()), report)
    }

    func testUSBReportIsNotPublishedWhenExportDirectoryCannotBePrepared() throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: documents) }
        let obstruction = documents.appendingPathComponent("Probe Reports")
        try Data().write(to: obstruction)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let report = ProbeReport(startedAt: date, finishedAt: date, outcome: .partial, route: nil,
                                 advertisement: nil, metadata: nil, disconnectConfirmed: true, reason: nil)

        XCTAssertThrowsError(try report.saveUSBReport(in: documents))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: documents.path), ["Probe Reports"])
    }

    func testLegacyReportUpgradeMatchesOnlyOriginalDirectFilesAndKeepsBytes() throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: documents) }
        let id = "ABCDEF01-2345-6789-ABCD-EF0123456789"
        let name = "M2-probe-\(id).json"
        let legacy = documents.appendingPathComponent(name)
        let bytes = Data("synthetic report".utf8)
        try bytes.write(to: legacy)
        for lookalike in ["M2-probe-\(id.lowercased()).json", "M2-probe-not-a-uuid.json", "M2-probe-\(id).JSON"] {
            // The lowercase UUID can alias the real file on a case-insensitive volume.
            let url = documents.appendingPathComponent(lookalike)
            if !FileManager.default.fileExists(atPath: url.path) { try bytes.write(to: url) }
        }
        let unrelated = documents.appendingPathComponent("other.json")
        try bytes.write(to: unrelated)
        let directory = documents.appendingPathComponent("M2-probe-\(UUID().uuidString).json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try bytes.write(to: directory.appendingPathComponent(name))
        try FileManager.default.createSymbolicLink(
            at: documents.appendingPathComponent("M2-probe-\(UUID().uuidString).json"), withDestinationURL: unrelated)

        var excluded: [String] = []
        try ProbeReport.excludeLegacyUSBReports(in: documents) { url in
            excluded.append(url.lastPathComponent)
        }
        XCTAssertEqual(excluded, [name])
        XCTAssertEqual(try Data(contentsOf: legacy), bytes)
    }

    #if canImport(Darwin)
    func testLegacyReportUpgradeSetsVerifiedBackupExclusionInPlace() throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: documents) }
        let legacy = documents.appendingPathComponent("M2-probe-\(UUID().uuidString).json")
        let bytes = Data("legacy synthetic report".utf8)
        try bytes.write(to: legacy)

        try ProbeReport.excludeLegacyUSBReports(in: documents)
        try ProbeReport.excludeLegacyUSBReports(in: documents)
        let fresh = URL(fileURLWithPath: legacy.path)
        XCTAssertEqual(try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try Data(contentsOf: fresh), bytes)
    }

    func testUSBReportIsPublishedInBackupExcludedDirectory() throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: documents) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let report = ProbeReport(startedAt: date, finishedAt: date, outcome: .partial, route: nil,
                                 advertisement: nil, metadata: nil, disconnectConfirmed: true, reason: nil)

        let destination = try report.saveUSBReport(in: documents)
        let directory = destination.deletingLastPathComponent()
        XCTAssertEqual(directory.lastPathComponent, "Probe Reports")
        XCTAssertEqual(directory.deletingLastPathComponent().standardizedFileURL.path,
                       documents.standardizedFileURL.path)
        let freshDirectory = URL(fileURLWithPath: directory.path, isDirectory: true)
        XCTAssertEqual(try freshDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
                       true)
        XCTAssertEqual(try Data(contentsOf: destination), try report.usbReportData())
    }
    #endif

    #if targetEnvironment(simulator)
    func testSimulatorBackendFailsWithoutUsingBluetooth() {
        let session = ProbeSession(makeRadio: { ProbeBluetooth() })
        attemptStart(session)
        XCTAssertEqual(session.report?.outcome, .failed)
        XCTAssertEqual(session.report?.reason, "Bluetooth is disabled in the simulator build.")
    }
    #endif

    private func start(_ radio: TestRadio) -> ProbeSession {
        let session = ProbeSession(makeRadio: { radio })
        attemptStart(session)
        return session
    }

    private func attemptStart(_ session: ProbeSession, archiveAndSyncVerified: Bool = true, approved: Bool = true) {
        session.archiveAndSyncVerified = archiveAndSyncVerified
        session.approved = approved
        session.start()
    }

    private func makeCandidate(route: ProbeCandidate.Route) -> ProbeCandidate {
        ProbeCandidate(id: UUID(), name: "Synthetic Pendant", route: route, advertisement: nil)
    }

    private func wait(for phase: ProbeSession.Phase, in session: ProbeSession) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while session.phase != phase && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(session.phase, phase)
    }
}

@MainActor
private final class TestRadio: ProbeRadio {
    enum Call: Equatable {
        case start, retrieve, scan, stopScan, connect(UUID), disconnect, shutdown
    }

    var onEvent: ((ProbeRadioEvent) -> Void)?
    private(set) var calls: [Call] = []
    private let connected: [ProbeCandidate]
    private var disconnectCallback = ProbeBluetooth.DisconnectCallback()

    init(connected: [ProbeCandidate] = []) { self.connected = connected }

    func start() { calls.append(.start) }
    func connectedCandidates() -> [ProbeCandidate] {
        calls.append(.retrieve)
        return connected
    }
    func scan() { calls.append(.scan) }
    func stopScan() { calls.append(.stopScan) }
    func connect(to id: UUID) { calls.append(.connect(id)) }
    func disconnect() {
        disconnectCallback.isDisconnecting = true
        calls.append(.disconnect)
    }
    func shutdown() { calls.append(.shutdown) }
    func emit(_ event: ProbeRadioEvent) { onEvent?(event) }
    func coreBluetoothDidDisconnect(error: Error?) { emit(disconnectCallback.event(for: error)) }
}
