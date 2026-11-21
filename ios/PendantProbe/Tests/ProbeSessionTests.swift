import XCTest
@testable import PendantProbe

@MainActor
final class ProbeSessionTests: XCTestCase {
    func testRadioDoesNotStartWithoutBothConfirmations() {
        let radio = TestRadio()
        let session = ProbeSession(makeRadio: { radio })
        session.start(archiveAndSyncVerified: false, approved: true)
        session.start(archiveAndSyncVerified: true, approved: false)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(radio.calls, [])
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
        radio.emit(.disconnected)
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
        radio.emit(.disconnected)
        XCTAssertEqual(session.report?.outcome, .partial)
        XCTAssertEqual(session.report?.advertisement, advertisement)
        XCTAssertEqual(session.report?.metadata?.batteryPercent, 0)
    }

    func testScanTimeoutDoesNotConnectAutomatically() async throws {
        let radio = TestRadio()
        let session = ProbeSession(makeRadio: { radio }, scanTimeout: .milliseconds(1))
        session.start(archiveAndSyncVerified: true, approved: true)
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
        radio.emit(.disconnected)
        XCTAssertEqual(session.report?.metadata, discovered)
        XCTAssertEqual(session.report?.outcome, .failed)
        XCTAssertEqual(session.report?.reason, "The selected device did not expose the Pendant service.")
        XCTAssertEqual(session.report?.disconnectConfirmed, true)
    }

    func testScanTimeoutPreservesDiscoveredCandidateForSelection() async throws {
        let radio = TestRadio()
        let session = ProbeSession(makeRadio: { radio }, scanTimeout: .milliseconds(1))
        session.start(archiveAndSyncVerified: true, approved: true)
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
        radio.emit(.disconnected)
        oldCallback?(.ready)
        XCTAssertEqual(session.report?.outcome, .stopped)
        XCTAssertNil(session.report?.metadata)
        XCTAssertEqual(radio.calls.last, .shutdown)
    }

    func testReadFailureDisconnectsAndDoesNotRetry() {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = start(radio)
        radio.emit(.ready)
        session.choose(candidate.id)
        radio.emit(.failure("Bluetooth authentication failed."))
        XCTAssertEqual(radio.calls.last, .disconnect)
        radio.emit(.disconnected)
        XCTAssertEqual(session.report?.outcome, .failed)
        XCTAssertEqual(session.report?.reason, "Bluetooth authentication failed.")
        XCTAssertEqual(radio.calls, [.start, .retrieve, .stopScan, .connect(candidate.id), .disconnect, .shutdown])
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

    func testReadTimeoutExportsOnlyMetadataReceivedBeforeDisconnect() async throws {
        let candidate = makeCandidate(route: .alreadyConnected)
        let radio = TestRadio(connected: [candidate])
        let session = ProbeSession(makeRadio: { radio }, connectionTimeout: .milliseconds(10))
        session.start(archiveAndSyncVerified: true, approved: true)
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
        radio.emit(.disconnected)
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
        session.start(archiveAndSyncVerified: true, approved: true)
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
        for malformed: Data? in [nil, Data(), Data([101]), Data([1, 2])] {
            var metadata = ProbeMetadata()
            ProbeGATT.Reading.battery.record(malformed, in: &metadata)
            XCTAssertNil(metadata.batteryPercent)
            XCTAssertEqual(metadata.notes.count, 1)
        }
        for malformed: Data? in [nil, Data([0xff]), Data([0]), Data(" ".utf8)] {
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

    #if targetEnvironment(simulator)
    func testSimulatorBackendFailsWithoutUsingBluetooth() {
        let session = ProbeSession(makeRadio: { ProbeBluetooth() })
        session.start(archiveAndSyncVerified: true, approved: true)
        XCTAssertEqual(session.report?.outcome, .failed)
        XCTAssertEqual(session.report?.reason, "Bluetooth is disabled in the simulator build.")
    }
    #endif

    private func start(_ radio: TestRadio) -> ProbeSession {
        let session = ProbeSession(makeRadio: { radio })
        session.start(archiveAndSyncVerified: true, approved: true)
        return session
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

    init(connected: [ProbeCandidate] = []) { self.connected = connected }

    func start() { calls.append(.start) }
    func connectedCandidates() -> [ProbeCandidate] {
        calls.append(.retrieve)
        return connected
    }
    func scan() { calls.append(.scan) }
    func stopScan() { calls.append(.stopScan) }
    func connect(to id: UUID) { calls.append(.connect(id)) }
    func disconnect() { calls.append(.disconnect) }
    func shutdown() { calls.append(.shutdown) }
    func emit(_ event: ProbeRadioEvent) { onEvent?(event) }
}
