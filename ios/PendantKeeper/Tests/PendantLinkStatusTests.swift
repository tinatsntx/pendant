import Foundation
import XCTest
@testable import PendantKeeper

/// The Pendant card (parity plan Phase 1): battery from the standard Battery Service, signal from `readRSSI`, and
/// Today's pull-to-sync. Synthetic bytes only; nothing here touches a radio.
final class PendantLinkStatusTests: XCTestCase {
    private func keeperSource(_ name: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("App/" + name), encoding: .utf8)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func section(_ text: String, from start: String, to end: String) -> String {
        guard let lower = text.range(of: start) else { XCTFail("missing " + start); return "" }
        guard let upper = text.range(of: end, range: lower.upperBound..<text.endIndex) else { XCTFail("missing " + end); return "" }
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    // MARK: Battery byte to percent

    func testBatteryLevelIsOneByteZeroToOneHundred() {
        XCTAssertEqual(PendantBattery.percent(Data([0])), 0)
        XCTAssertEqual(PendantBattery.percent(Data([77])), 77)
        XCTAssertEqual(PendantBattery.percent(Data([95])), 95)
        XCTAssertEqual(PendantBattery.percent(Data([100])), 100)
        XCTAssertEqual(PendantBattery.label(95), "95%")
        XCTAssertEqual(PendantBattery.label(100), "100%")
    }

    /// UNVERIFIED (rule 7): the sources read the first byte as 0...100 and check neither length nor range. Anything
    /// else fails safe to "—", never a guessed percentage.
    func testUnverifiedBatteryShapesFailSafeToADash() {
        XCTAssertNil(PendantBattery.percent(nil))
        XCTAssertNil(PendantBattery.percent(Data()))
        XCTAssertNil(PendantBattery.percent(Data([101])))
        XCTAssertNil(PendantBattery.percent(Data([255])))
        XCTAssertNil(PendantBattery.percent(Data([50, 0])), "a longer value is not assumed to be a percentage")
        XCTAssertEqual(PendantBattery.label(nil), "—")
        XCTAssertEqual(PendantBattery.label(101), "—")
        XCTAssertEqual(PendantBattery.label(-1), "—")
    }

    /// The UUIDs match the Probe's cited reading and the Bluetooth SIG Battery Service / Battery Level.
    func testBatteryUUIDsMatchTheProbeAndCiteSources() throws {
        XCTAssertEqual(PendantBattery.service, "180F")
        XCTAssertEqual(PendantBattery.level, "2A19")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let probe = try String(contentsOf: root.appendingPathComponent("PendantProbe/App/ProbeGATT.swift"), encoding: .utf8)
        XCTAssertTrue(probe.contains(#"self == .battery ? "180F""#))
        XCTAssertTrue(probe.contains(#"self == .battery ? "2A19""#))
        let source = try keeperSource("PendantLinkStatus.swift")
        XCTAssertTrue(source.contains("pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f src/pendant_client/__init__.py:17-19"))
        XCTAssertTrue(source.contains("pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f src/pendant_client/ble.py:450-455"))
        XCTAssertTrue(source.contains("omi@fab07e226686d94f8ae506f5f83c64de947f53b6 desktop/macos/Desktop/Sources/Bluetooth/DeviceUUIDs.swift:52-55"))
        XCTAssertTrue(source.contains("LimitlessDeviceConnection.swift:1029-1042"))
        XCTAssertTrue(source.contains("// UNVERIFIED: that the Pendant always returns exactly one byte"))
    }

    // MARK: Signal

    func testSignalFormatting() {
        XCTAssertEqual(PendantSignal.label(-50), "Strong (−50 dBm)")
        XCTAssertEqual(PendantSignal.label(-65), "Strong (−65 dBm)")
        XCTAssertEqual(PendantSignal.label(-66), "Fair (−66 dBm)")
        XCTAssertEqual(PendantSignal.label(-80), "Fair (−80 dBm)")
        XCTAssertEqual(PendantSignal.label(-81), "Weak (−81 dBm)")
        XCTAssertEqual(PendantSignal.label(-127), "Weak (−127 dBm)")
        // CoreBluetooth's 127 means no reading; zero, positives and out-of-range values aren't readings either.
        for value in [127, 0, 5, -128, -1000] {
            XCTAssertNil(PendantSignal.dBm(value), "\(value)")
            XCTAssertEqual(PendantSignal.label(value), "—", "\(value)")
        }
        XCTAssertEqual(PendantSignal.label(nil), "—")
    }

    // MARK: Refresh scheduling

    func testScheduleReadsSignalEveryTickAndBatteryAboutOnceAMinute() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(PendantLinkSchedule.due(now: start, connected: false, lastSignal: nil, lastBattery: nil), .nothing)
        XCTAssertEqual(PendantLinkSchedule.due(now: start, connected: true, lastSignal: nil, lastBattery: nil),
                       .init(signal: true, battery: true))
        let tick = start.addingTimeInterval(PendantLinkSchedule.tick)
        XCTAssertEqual(PendantLinkSchedule.due(now: tick, connected: true, lastSignal: start, lastBattery: start),
                       .init(signal: true, battery: false))
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(1), connected: true, lastSignal: start, lastBattery: start),
                       .nothing)
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(60), connected: true, lastSignal: start, lastBattery: start),
                       .init(signal: true, battery: true))
        // A clock set backwards doesn't stall the reads.
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(-30), connected: true, lastSignal: start, lastBattery: start),
                       .init(signal: true, battery: true))
    }

    @MainActor
    func testLinkStatusShowsReadingsOnlyWhileConnected() async throws {
        let link = PendantLinkStatus()
        var requests: [PendantLinkSchedule.Due] = []
        link.request = { requests.append($0) }
        let start = Date(timeIntervalSince1970: 2_000_000)

        // Nothing connected: dashes, and no read is asked for.
        link.tick(now: start)
        XCTAssertTrue(requests.isEmpty)
        link.battery(Data([90]))
        link.signal(-60)
        XCTAssertEqual(link.batteryLabel, "—")
        XCTAssertEqual(link.signalLabel, "—")

        link.linked()
        XCTAssertEqual(link.batteryLabel, "—", "nothing read yet on this link")
        link.tick(now: start)
        XCTAssertEqual(requests, [.init(signal: true, battery: true)])
        link.battery(Data([96]))
        link.signal(-58)
        XCTAssertEqual(link.batteryLabel, "96%")
        XCTAssertEqual(link.signalLabel, "Strong (−58 dBm)")

        // Signal updates on later ticks while connected; battery waits for its own interval.
        link.tick(now: start.addingTimeInterval(5))
        XCTAssertEqual(requests.last, .init(signal: true, battery: false))
        link.signal(-83)
        XCTAssertEqual(link.signalLabel, "Weak (−83 dBm)")
        link.tick(now: start.addingTimeInterval(6))
        XCTAssertEqual(requests.count, 2, "no read before the next interval")

        // A failed read shows a dash rather than the old value.
        link.signal(nil)
        XCTAssertEqual(link.signalLabel, "—")
        link.battery(nil)
        XCTAssertEqual(link.batteryLabel, "—")
        link.battery(Data([77]))
        // A promoted link calls linked() again: the readings stay.
        link.linked()
        XCTAssertEqual(link.batteryLabel, "77%")

        // Closing the link clears everything and the next link reads at once.
        link.closed()
        XCTAssertEqual(link.batteryLabel, "—")
        XCTAssertEqual(link.signalLabel, "—")
        XCTAssertFalse(link.connected)
        link.linked()
        link.tick(now: start.addingTimeInterval(7))
        XCTAssertEqual(requests.last, .init(signal: true, battery: true))
    }

    // MARK: Service discovery routing (BLE layer)

    /// With no battery discovery outstanding, the Pendant-service path behaves exactly as before: proceed with one
    /// Pendant service and no error, fail otherwise.
    func testPendantDiscoveryIsUnchangedWithoutABatteryDiscovery() {
        typealias D = PendantServiceDiscovery
        XCTAssertEqual(D.route(awaitingPendant: true, awaitingBattery: false, foundPendant: true, failed: false), .pendant)
        XCTAssertEqual(D.route(awaitingPendant: true, awaitingBattery: false, foundPendant: false, failed: false), .pendantFailed)
        XCTAssertEqual(D.route(awaitingPendant: true, awaitingBattery: false, foundPendant: true, failed: true), .pendantFailed)
        XCTAssertEqual(D.route(awaitingPendant: true, awaitingBattery: false, foundPendant: false, failed: true), .pendantFailed)
    }

    /// A battery discovery never lets the Pendant path proceed without its service and never fails it: every
    /// combination either proceeds with the service, or is charged to the battery and leaves the Pendant
    /// discovery to the next callback.
    func testBatteryDiscoveryNeverMakesThePendantPathProceedWithoutItsService() {
        typealias D = PendantServiceDiscovery
        for awaitingPendant in [false, true] {
            for foundPendant in [false, true] {
                for failed in [false, true] {
                    let route = D.route(awaitingPendant: awaitingPendant, awaitingBattery: true,
                                        foundPendant: foundPendant, failed: failed)
                    XCTAssertNotEqual(route, .pendantFailed)
                    if route == .pendant { XCTAssertTrue(awaitingPendant && foundPendant && !failed) }
                    if !awaitingPendant { XCTAssertEqual(route, .battery) }
                }
            }
        }
        // Battery answered first (no Pendant service listed yet): battery; the Pendant callback follows.
        XCTAssertEqual(D.route(awaitingPendant: true, awaitingBattery: true, foundPendant: false, failed: false), .battery)
        XCTAssertEqual(D.route(awaitingPendant: true, awaitingBattery: false, foundPendant: true, failed: false), .pendant)
        // An unsolicited callback is dropped.
        XCTAssertEqual(D.route(awaitingPendant: false, awaitingBattery: false, foundPendant: true, failed: false), .ignore)
    }

    /// The radio's battery and signal code reads only: no write, no notification change, no command, and the
    /// battery service is looked up only while no Pendant-service discovery is outstanding.
    func testBatteryAndSignalReadsNeverUseTheCommandChannel() throws {
        let radio = try keeperSource("KeeperBluetooth.swift")
        let reads = section(radio, from: "    func peripheral(_ p: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {",
                            to: "    func disconnect() {")
        let battery = section(radio, from: "        if s.uuid == Self.batteryService {", to: "        guard !closing, target === p, s.uuid == Self.service else { return }")
        let value = section(radio, from: "        if c.uuid == Self.batteryLevel {", to: "        guard !closing, target === p, c === rx else { return }")
        for code in [reads, battery, value] {
            XCTAssertFalse(code.isEmpty)
            for word in ["writeValue", "setNotifyValue", "KeeperWriteBoundary", "KeeperCommand", "CommandPolicy", "write(",
                         "event?(", "pending", "assembler", "tx", "rx ", "rx?"] {
                XCTAssertFalse(code.contains(word), "battery/signal code mentions " + word)
            }
        }
        XCTAssertTrue(reads.contains("p.readRSSI()"))
        XCTAssertTrue(reads.contains("p.readValue(for: level)"))
        XCTAssertTrue(reads.contains("} else if !batteryDiscovery, pendantDiscoveries == 0 {"))
        XCTAssertTrue(reads.contains("p.discoverServices([Self.batteryService])"))
        // The battery value's branch never sees the Pendant's notifications.
        XCTAssertTrue(value.contains("guard !closing, target === p, c === batteryCharacteristic else { return }"))
        // Each Pendant-service discovery is counted, and the old checks run through the router.
        XCTAssertEqual(radio.components(separatedBy: "p.discoverServices(").count - 1, 2)
        XCTAssertTrue(radio.contains("pendantDiscoveries += 1\n            p.discoverServices([Self.service])"))
        XCTAssertTrue(radio.contains("event?(.failed(\"Pendant service discovery failed.\" + errorSuffix(error)))"))
        // A closed link forgets every reading and outstanding battery request.
        let clear = section(radio, from: "    private func clear() {", to: "\n    }\n")
        for line in ["pendantDiscoveries = 0", "batteryDiscovery = false", "batteryCharacteristic = nil",
                     "batteryUnavailable = false", "link.closed()"] {
            XCTAssertTrue(clear.contains(line), line)
        }
        // The pure status file holds no CoreBluetooth or command code at all.
        let status = try keeperSource("PendantLinkStatus.swift")
        XCTAssertFalse(status.contains("import CoreBluetooth"))
        for word in ["KeeperCommand.", "CommandPolicy.", "writeValue", ".write("] {
            XCTAssertFalse(status.contains(word), word)
        }
    }

    // MARK: Pull-to-sync

    func testPullToSyncStartsOnlyWhenSyncNowWould() {
        XCTAssertEqual(TodayPullToSync.decide(idle: true, canSync: true), .start)
        XCTAssertEqual(TodayPullToSync.decide(idle: true, canSync: false), .unavailable)
        XCTAssertEqual(TodayPullToSync.decide(idle: false, canSync: false), .busy)
        XCTAssertEqual(TodayPullToSync.decide(idle: false, canSync: true), .busy, "never a second transfer")
    }

    /// Today's pull calls the same entry point as the Sync tab's button, and nothing else on the engine.
    func testPullToSyncUsesTheSyncNowEntryPoint() throws {
        let tab = try keeperSource("RecordingsTab.swift")
        let pull = section(tab, from: "    private func pullToSync() async {", to: "\n    }\n")
        XCTAssertTrue(pull.contains("switch TodayPullToSync.decide(idle: engine.phase == .idle, canSync: engine.canSync) {"))
        XCTAssertTrue(pull.contains("case .start:\n            pullNote = nil\n            engine.syncNow()"))
        XCTAssertEqual(pull.components(separatedBy: "engine.").count - 1, 4, "phase, canSync, syncNow, libraryProblem only")
        XCTAssertTrue(tab.contains("pullToSync: pullToSync, syncStatus: todaySyncStatus,"))
        let views = try keeperSource("KeeperViews.swift")
        XCTAssertTrue(views.contains("engine.syncNow()"))
    }
}
