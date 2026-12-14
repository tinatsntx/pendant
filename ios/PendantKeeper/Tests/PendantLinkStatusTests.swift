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
        XCTAssertEqual(PendantLinkSchedule.due(now: start, connected: false, access: .standby, lastSignal: nil, lastBattery: nil), .nothing)
        XCTAssertEqual(PendantLinkSchedule.due(now: start, connected: true, access: .standby, lastSignal: nil, lastBattery: nil),
                       .init(signal: true, battery: true))
        let tick = start.addingTimeInterval(PendantLinkSchedule.tick)
        XCTAssertEqual(PendantLinkSchedule.due(now: tick, connected: true, access: .standby, lastSignal: start, lastBattery: start),
                       .init(signal: true, battery: false))
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(1), connected: true, access: .standby, lastSignal: start, lastBattery: start),
                       .nothing)
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(60), connected: true, access: .standby, lastSignal: start, lastBattery: start),
                       .init(signal: true, battery: true))
        // Blocked during setup, stop, cleanup and storage work.
        XCTAssertEqual(PendantLinkSchedule.due(now: start, connected: true, access: .blocked, lastSignal: nil, lastBattery: nil),
                       .nothing)
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(600), connected: true, access: .blocked,
                                               lastSignal: start, lastBattery: start), .nothing)
        // A clock set backwards doesn't stall the reads.
        XCTAssertEqual(PendantLinkSchedule.due(now: start.addingTimeInterval(-30), connected: true, access: .standby, lastSignal: start, lastBattery: start),
                       .init(signal: true, battery: true))
    }

    @MainActor
    func testLinkStatusShowsReadingsOnlyWhileConnected() async throws {
        let link = PendantLinkStatus()
        link.readAccess = { .standby }
        var requests: [PendantLinkSchedule.Due] = []
        link.request = { due in
            requests.append(due)
            return due
        }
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

        // While sampling is blocked, no read is asked for and the last values stay; the first idle tick reads.
        let before = requests.count
        link.readAccess = { .blocked }
        link.tick(now: start.addingTimeInterval(120))
        link.tick(now: start.addingTimeInterval(180))
        XCTAssertEqual(requests.count, before)
        XCTAssertEqual(link.signalLabel, "Weak (−83 dBm)")
        XCTAssertEqual(link.batteryLabel, "96%")
        link.readAccess = { .standby }
        link.tick(now: start.addingTimeInterval(181))
        XCTAssertEqual(requests.last, .init(signal: true, battery: true))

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
        link.tick(now: start.addingTimeInterval(200))
        XCTAssertEqual(requests.last, .init(signal: true, battery: true))
    }

    /// Codex P2: a read the radio refused (its fence closed) doesn't wait out the interval; the next tick asks again.
    @MainActor
    func testARefusedReadIsRetriedOnTheNextTick() async throws {
        let link = PendantLinkStatus()
        link.readAccess = { .standby }
        var requests: [PendantLinkSchedule.Due] = []
        var accept = PendantLinkSchedule.Due.nothing
        link.request = { due in
            requests.append(due)
            return PendantLinkSchedule.Due(signal: due.signal && accept.signal, battery: due.battery && accept.battery)
        }
        let start = Date(timeIntervalSince1970: 3_000_000)
        link.linked()
        link.tick(now: start)
        link.tick(now: start.addingTimeInterval(5))
        XCTAssertEqual(requests, [.init(signal: true, battery: true), .init(signal: true, battery: true)])
        // Signal accepted, battery refused (a Pendant discovery outstanding): only the battery is asked again.
        accept = .init(signal: true, battery: false)
        link.tick(now: start.addingTimeInterval(10))
        link.tick(now: start.addingTimeInterval(11))
        XCTAssertEqual(requests.last, .init(signal: false, battery: true))
        accept = .init(signal: true, battery: true)
        link.tick(now: start.addingTimeInterval(12))
        XCTAssertEqual(requests.last, .init(signal: false, battery: true))
        let count = requests.count
        link.tick(now: start.addingTimeInterval(13))
        XCTAssertEqual(requests.count, count, "both accepted: nothing due again yet")
    }

    @MainActor
    func testMissingCallbacksExpireAndDownloadSamplingRecovers() async throws {
        let link = PendantLinkStatus()
        link.linked()
        XCTAssertEqual(link.displayedBattery, "Waiting")
        let recorder = UUID(), generation = UUID()
        link.readAccess = { .receiving(recorder: recorder, generation: generation) }
        var requests: [PendantLinkSchedule.Due] = []
        link.request = { due in requests.append(due); return due }
        let now = Date(timeIntervalSince1970: 1_000_000)
        link.tick(now: now)
        XCTAssertEqual(link.displayedBattery, "Reading…")
        link.battery(Data([89]))
        link.signal(-55)
        link.tick(now: now + 120)
        XCTAssertEqual(link.displayedBattery, "89%")
        link.tick(now: now + 125)
        XCTAssertEqual(link.displayedBattery, "Unavailable")
        XCTAssertEqual(link.displayedSignal, "Unavailable")
        XCTAssertEqual(requests.count, 2)
        link.tick(now: now + 240)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests.last, .init(signal: true, battery: true))
        link.battery(Data([84]))
        link.signal(-70)
        XCTAssertEqual(link.displayedBattery, "84%")
        XCTAssertEqual(link.displayedSignal, "Fair (−70 dBm)")
        link.closed()
        XCTAssertEqual(link.displayedBattery, "—")
        link.linked()
        XCTAssertEqual(link.displayedSignal, "Waiting")
    }

    func testStandbyPermissionOpensOnlyOnAnIdleStandbyLink() {
        func fence(closing: Bool = false, draining: Bool = false, standby: Bool = true, engineAttempt: Bool = false,
                   writes: Int = 0, discoveries: Int = 0, connected: Bool = true) -> Bool {
            PendantLinkFence.open(closing: closing, draining: draining, standby: standby, engineAttempt: engineAttempt,
                                  unansweredWrites: writes, pendantDiscoveries: discoveries, connected: connected,
                                  access: .standby, recorder: UUID(), generation: nil, subscribed: false)
        }
        XCTAssertTrue(fence())
        XCTAssertFalse(fence(closing: true))
        XCTAssertFalse(fence(draining: true))
        XCTAssertFalse(fence(standby: false), "a link promoted to an attempt")
        XCTAssertFalse(fence(engineAttempt: true))
        XCTAssertFalse(fence(writes: 1), "a status, STOP or storage-free write unanswered")
        XCTAssertFalse(fence(discoveries: 1), "Pendant GATT setup under way")
        XCTAssertFalse(fence(connected: false))
    }

    func testDownloadPermissionRequiresTheSameLiveStreamAndNoRadioWork() {
        let recorder = UUID(), generation = UUID()
        func fence(closing: Bool = false, draining: Bool = false, standby: Bool = false, engineAttempt: Bool = true,
                   writes: Int = 0, discoveries: Int = 0, connected: Bool = true, subscribed: Bool = true,
                   permission: PendantLinkAccess? = nil) -> Bool {
            PendantLinkFence.open(closing: closing, draining: draining, standby: standby, engineAttempt: engineAttempt,
                                  unansweredWrites: writes, pendantDiscoveries: discoveries, connected: connected,
                                  access: permission ?? .receiving(recorder: recorder, generation: generation),
                                  recorder: recorder, generation: generation, subscribed: subscribed)
        }
        XCTAssertTrue(fence())
        XCTAssertFalse(fence(permission: .blocked))
        XCTAssertFalse(fence(permission: .standby))
        XCTAssertFalse(fence(permission: .receiving(recorder: UUID(), generation: generation)))
        XCTAssertFalse(fence(permission: .receiving(recorder: recorder, generation: UUID())))
        XCTAssertFalse(fence(closing: true))
        XCTAssertFalse(fence(draining: true))
        XCTAssertFalse(fence(standby: true))
        XCTAssertFalse(fence(engineAttempt: false))
        XCTAssertFalse(fence(writes: 1))
        XCTAssertFalse(fence(discoveries: 1))
        XCTAssertFalse(fence(connected: false))
        XCTAssertFalse(fence(subscribed: false))
    }

    func testOnlyTheActiveCardCanStartReadsAndAllFollowUpsRecheckTheFence() throws {
        let engine = try keeperSource("SyncEngine.swift")
        XCTAssertTrue(engine.contains("var linkReadsAllowed: Bool { phase == .idle && activeFreeingJobs == 0 && !maintainingStorage }"))
        XCTAssertEqual(engine.components(separatedBy: "linkReadsAllowed").count - 1, 1, "sync never consults it")
        let views = try keeperSource("KeeperViews.swift")
        let card = section(views, from: "private struct PendantStatusRows: View {", to: "\n}\n")
        XCTAssertTrue(card.contains("guard scenePhase == .active else {\n                    link.readAccess = { .blocked }"))
        XCTAssertTrue(card.contains("link.readAccess = { [weak engine] in engine?.pendantLinkAccess ?? .blocked }"))
        XCTAssertTrue(card.contains(".onDisappear { link.readAccess = { .blocked } }"))
        XCTAssertEqual(card.components(separatedBy: "link.tick(").count - 1, 2)
        XCTAssertTrue(card.contains("private func readNowIfActive() {\n        guard scenePhase == .active else { return }"))

        let radio = try keeperSource("KeeperBluetooth.swift")
        let fence = section(radio, from: "    private func linkStatusPeripheral() -> CBPeripheral? {", to: "\n    }\n")
        XCTAssertTrue(fence.contains("PendantLinkFence.open(closing: closing, draining: draining != nil, standby: watching == p.identifier,"))
        XCTAssertTrue(fence.contains("engineAttempt: event != nil, unansweredWrites: pending.count,"))
        XCTAssertTrue(fence.contains("pendantDiscoveries: pendantDiscoveries, connected: p.state == .connected,"))
        XCTAssertTrue(fence.contains("access: link.readAccess(), recorder: p.identifier, generation: generation,"))
        XCTAssertTrue(fence.contains("subscribed: notificationsReady"))
        XCTAssertTrue(radio.contains("private var notificationsReady: Bool { rx?.isNotifying == true }"))
        let read = section(radio, from: "    private func readLinkStatus(", to: "\n    }\n")
        XCTAssertTrue(read.contains("guard let p = linkStatusPeripheral() else { return .nothing }"))
        for (name, end) in [("    private func discoveredBattery(", "\n    }\n"), ("    private func discoveredBatteryLevel(", "\n    }\n")] {
            let body = section(radio, from: name, to: end)
            let closed = section(body, from: "guard linkStatusPeripheral() === p else {", to: "            return\n")
            XCTAssertFalse(closed.isEmpty, name)
            for op in ["discoverCharacteristics", "discoverServices", "readValue", "readRSSI", "batteryUnavailable", "link.battery"] {
                XCTAssertFalse(closed.contains(op), name + " issues " + op + " with the fence closed")
            }
        }
        // Every battery and signal GATT operation sits in those three fenced functions.
        let fenced = read + section(radio, from: "    private func discoveredBattery(", to: "    func disconnect() {")
        for op in ["p.readRSSI()", "p.readValue(for: level)", "p.discoverCharacteristics([Self.batteryLevel], for: service)",
                   "p.discoverServices([Self.batteryService])"] {
            XCTAssertEqual(radio.components(separatedBy: op).count - 1, fenced.components(separatedBy: op).count - 1, op)
        }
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

    /// Review round 3, bug 4: a battery discovery is issued only while no Pendant discovery is outstanding (the
    /// radio's fence), so when both are outstanding the first callback answers the battery's, even if the Pendant
    /// service is already cached in `p.services` (a restored peripheral). It must not move Pendant setup forward.
    func testWhenBothDiscoveriesAreOutstandingTheFirstCallbackIsTheBatterys() {
        for foundPendant in [false, true] {
            for failed in [false, true] {
                XCTAssertEqual(PendantServiceDiscovery.route(awaitingPendant: true, awaitingBattery: true,
                                                             foundPendant: foundPendant, failed: failed), .battery,
                               "foundPendant \(foundPendant), failed \(failed)")
            }
        }
        // The Pendant's own callback then follows the old rule exactly, error included.
        XCTAssertEqual(PendantServiceDiscovery.route(awaitingPendant: true, awaitingBattery: false, foundPendant: true, failed: true),
                       .pendantFailed)
    }

    /// A battery discovery never lets the Pendant path proceed without its service and never fails it: every
    /// combination is the battery's, and leaves the Pendant discovery to the next callback.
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
                         "event?(", "pending.append", "pending.remove", "pending =", "assembler", "tx", "rx ", "rx?"] {
                XCTAssertFalse(code.contains(word), "battery/signal code mentions " + word)
            }
        }
        XCTAssertTrue(reads.contains("p.readRSSI()"))
        XCTAssertTrue(reads.contains("p.readValue(for: level)"))
        XCTAssertTrue(reads.contains("guard due.battery, !batteryUnavailable, !batteryDiscovery else { return started }"))
        XCTAssertTrue(reads.contains("p.discoverServices([Self.batteryService])"))
        // The battery value's branch never sees the Pendant's notifications.
        XCTAssertTrue(value.contains("guard !closing, target === p, c === batteryCharacteristic else { return }"))
        // Each Pendant-service discovery is counted, and the old checks run through the router.
        XCTAssertEqual(radio.components(separatedBy: "p.discoverServices(").count - 1, 2)
        XCTAssertTrue(radio.contains("pendantDiscoveries += 1\n            p.discoverServices([Self.service])"))
        // The Pendant's failure carries its own error, as on main; a battery callback's error is never charged to it.
        XCTAssertTrue(radio.contains("event?(.failed(\"Pendant service discovery failed.\" + errorSuffix(error)))"))
        XCTAssertFalse(radio.contains("chargedDiscoveryError"))
        // A closed link forgets every reading and outstanding battery request.
        let clear = section(radio, from: "    private func clear() {", to: "\n    }\n")
        for line in ["pendantDiscoveries = 0", "batteryDiscovery = false", "batteryCharacteristic = nil",
                     "batteryServiceFound = nil", "batteryUnavailable = false", "link.closed()"] {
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

    /// A pull that didn't sync keeps saying why on Today, and Today never shows the Sync tab's chooser text.
    func testTodayKeepsThePullOutcomeAndNeverShowsTheChooser() throws {
        let chooser = "Choose your Pendant. It appears here when this iPhone is already paired with it. Keeper syncs it right away."
        let tracker = TodayPullTracker()
        XCTAssertEqual(tracker.status(idle: false, choosing: true, canSync: false, exportWaiting: false, engineStatus: chooser), TodayPullToSync.choosePendantNote)
        XCTAssertEqual(tracker.status(idle: false, choosing: false, canSync: false, exportWaiting: false, engineStatus: "Downloading 12 pages…"),
                       "Downloading 12 pages…")
        XCTAssertEqual(tracker.status(idle: false, choosing: false, canSync: false, exportWaiting: false, engineStatus: chooser), TodayPullToSync.choosePendantNote)
        XCTAssertNil(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"))
        XCTAssertEqual(TodayPullToSync.outcome(chooser), TodayPullToSync.choosePendantNote)
        XCTAssertEqual(TodayPullToSync.outcome("Identify the original recorder used for the interrupted download."),
                       TodayPullToSync.choosePendantNote)
        XCTAssertEqual(TodayPullToSync.outcome("Sync now will start when the export finishes."), "Sync now will start when the export finishes.")
        XCTAssertEqual(TodayPullToSync.outcome("The Pendant didn’t answer the connection request."),
                       "The Pendant didn’t answer the connection request.")
        XCTAssertEqual(TodayPullToSync.outcome("  "), TodayPullToSync.finishedNote)
        let engine = try keeperSource("SyncEngine.swift")
        XCTAssertTrue(engine.contains("\"Choose your Pendant. It appears here"), "the chooser text this guards against")
        // The host feeds the tracker the attempt's own message (not the idle hint), only on Today.
        let tab = try keeperSource("RecordingsTab.swift")
        XCTAssertTrue(tab.contains("guard section == .today else { return }"))
        XCTAssertTrue(tab.contains("pull.phaseChanged(wasIdle: old == .idle, isIdle: new == .idle, message: engine.message)"))
        XCTAssertTrue(tab.contains("pull.status(idle: engine.phase == .idle, choosing: engine.phase == .choosing, canSync: engine.canSync,"))
    }

    /// Review round 2: a clean sync's outcome is its own message, even when maintenance starts in the same turn and
    /// the idle hint already says so.
    func testAPulledSyncReportsItsOwnOutcomeNotTheMaintenanceHint() {
        var tracker = TodayPullTracker()
        tracker.afterSyncNow(.running, journalProblem: nil)
        XCTAssertTrue(tracker.awaitingOutcome)
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Sync complete.")
        let maintenance = "Finishing iPhone storage maintenance before syncing…"
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: false, exportWaiting: false, engineStatus: maintenance), "Sync complete.")
        XCTAssertFalse(tracker.awaitingOutcome)
        // A failed attempt says why.
        tracker.afterSyncNow(.running, journalProblem: nil)
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Bluetooth is off.")
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"), "Bluetooth is off.")
    }

    /// Codex P2: with Bluetooth off or not allowed, `syncNow` fails synchronously and the engine is idle again before
    /// any phase change. The failure is kept as the pull's outcome, though `canSync` (which ignores Bluetooth) is true.
    func testASyncThatFailsInsideSyncNowKeepsItsMessage() {
        var tracker = TodayPullTracker()
        tracker.afterSyncNow(.notStarted("Bluetooth is off. Turn it on to sync."), journalProblem: nil)
        XCTAssertFalse(tracker.awaitingOutcome)
        XCTAssertEqual(tracker.note, .outcome("Bluetooth is off. Turn it on to sync."))
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"),
                       "Bluetooth is off. Turn it on to sync.")
        // An idle-to-idle "transition" changes nothing; the next sync's start clears it.
        tracker.phaseChanged(wasIdle: true, isIdle: true, message: "")
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"),
                       "Bluetooth is off. Turn it on to sync.")
        tracker.phaseChanged(wasIdle: true, isIdle: false, message: "")
        XCTAssertNil(tracker.note)
        // Pulled again, it fails the same way and says so again.
        tracker.afterSyncNow(.notStarted("Keeper isn’t allowed to use Bluetooth."), journalProblem: nil)
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"),
                       "Keeper isn’t allowed to use Bluetooth.")
    }

    /// Review round 2: notes don't go stale.
    func testPullNotesFollowTheSyncTheyBelongTo() {
        // A pull during a running sync joins it: no note now, its outcome when it ends.
        var tracker = TodayPullTracker()
        tracker.joinedRunningSync()
        XCTAssertNil(tracker.note)
        XCTAssertEqual(tracker.status(idle: false, choosing: false, canSync: false, exportWaiting: false, engineStatus: "Downloading…"), "Downloading…")
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Sync complete.")
        XCTAssertEqual(tracker.note, .outcome("Sync complete."))

        // "Can't sync" shows only while that is still true.
        tracker.couldNotStart("Unlock the iPhone to open the recording archive.")
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: false, exportWaiting: false, engineStatus: "x"),
                       "Unlock the iPhone to open the recording archive.")
        XCTAssertNil(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"))

        // A pull kept for an export says so only while the engine keeps it, and reports the kept sync's outcome.
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: true, engineStatus: "x"), TodayPullToSync.exportNote)
        XCTAssertNil(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"))
        // The export ends and starts it: the wait ends with the engine busy, so the sync itself reports.
        tracker.phaseChanged(wasIdle: true, isIdle: false, message: "Looking for your Pendant…")
        tracker.exportWaitEnded(idle: false, journalProblem: nil, dropped: false, message: "Looking for your Pendant…")
        XCTAssertTrue(tracker.awaitingOutcome)
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Sync complete.")
        XCTAssertEqual(tracker.note, .outcome("Sync complete."))
        // In either order of the two observers.
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        tracker.exportWaitEnded(idle: false, journalProblem: nil, dropped: false, message: "Looking for your Pendant…")
        tracker.phaseChanged(wasIdle: true, isIdle: false, message: "Looking for your Pendant…")
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Sync complete.")
        XCTAssertEqual(tracker.note, .outcome("Sync complete."))
        // Dropped (the owner left Keeper): nothing will start, so nothing is said.
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        tracker.exportWaitEnded(idle: true, journalProblem: nil, dropped: true, message: SyncEngine.keptForExportMessage)
        XCTAssertNil(tracker.note)
        XCTAssertFalse(tracker.awaitingOutcome)
        // #48 item 4: dropped is the engine's flag, whatever message was written meanwhile.
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        tracker.exportWaitEnded(idle: true, journalProblem: nil, dropped: true,
                                message: "Wait for the export to finish, then choose a Pendant.")
        XCTAssertNil(tracker.note)
        XCTAssertFalse(tracker.awaitingOutcome)
        // Started and ended at once: that is the outcome.
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        tracker.exportWaitEnded(idle: true, journalProblem: nil, dropped: false, message: "Bluetooth is off or unavailable.")
        XCTAssertEqual(tracker.note, .outcome("Bluetooth is off or unavailable."))
        // Held by a journal problem: shown only while it blocks syncing (#48 item 2).
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        tracker.exportWaitEnded(idle: true, journalProblem: "The sync journal can't be saved.", dropped: false, message: "x")
        XCTAssertEqual(tracker.note, .unavailable("The sync journal can't be saved."))
        XCTAssertFalse(tracker.awaitingOutcome)
        // Not waiting for an export: the wait's end changes nothing.
        tracker.exportWaitEnded(idle: true, journalProblem: nil, dropped: false, message: "Other.")
        XCTAssertEqual(tracker.note, .unavailable("The sync journal can't be saved."))

        // A storage check that can't start yet says so, and its outcome is kept when it runs.
        tracker.afterSyncNow(.storageCheckQueued, journalProblem: nil)
        XCTAssertEqual(tracker.note, .outcome(TodayPullToSync.storageCheckNote))
        XCTAssertTrue(tracker.awaitingOutcome)
        tracker.phaseChanged(wasIdle: true, isIdle: false, message: "")
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Storage check finished.")
        XCTAssertEqual(tracker.note, .outcome("Storage check finished."))

        // #48 item 2: a journal problem shows while it blocks syncing, and goes once Retry fixes it.
        tracker.afterSyncNow(.notStarted("The sync journal can't be read."), journalProblem: "The sync journal can't be read.")
        XCTAssertEqual(tracker.note, .unavailable("The sync journal can't be read."))
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: false, exportWaiting: false, engineStatus: "x"),
                       "The sync journal can't be read.")
        XCTAssertNil(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"))

        // Another sync (automatic) clears an outcome nobody waits for, and its end adds no note.
        tracker = TodayPullTracker()
        tracker.joinedRunningSync()
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Sync complete.")
        tracker.phaseChanged(wasIdle: true, isIdle: false, message: "")
        XCTAssertNil(tracker.note)
        tracker.phaseChanged(wasIdle: false, isIdle: true, message: "Automatic sync complete.")
        XCTAssertNil(tracker.note)
    }

    /// #48 item 2 (`exportWaitEnded` path): a journal problem that held the kept tap shows while it blocks syncing,
    /// and goes once Retry fixes it (`canSync` true again). It is never a sticky outcome.
    func testAJournalProblemAtTheExportsEndHidesOnceSyncingIsPossible() {
        var tracker = TodayPullTracker()
        tracker.afterSyncNow(.keptForExport, journalProblem: nil)
        tracker.exportWaitEnded(idle: true, journalProblem: "The last sync could not be closed.", dropped: false, message: "x")
        XCTAssertEqual(tracker.status(idle: true, choosing: false, canSync: false, exportWaiting: false, engineStatus: "x"),
                       "The last sync could not be closed.")
        XCTAssertNil(tracker.status(idle: true, choosing: false, canSync: true, exportWaiting: false, engineStatus: "x"))
    }

    /// Today's pull calls the same entry point as the Sync tab's button, and nothing else on the engine.
    func testPullToSyncUsesTheSyncNowEntryPoint() throws {
        let tab = try keeperSource("RecordingsTab.swift")
        let pull = section(tab, from: "    private func pullToSync() async {", to: "\n    }\n")
        XCTAssertTrue(pull.contains("switch TodayPullToSync.decide(idle: engine.phase == .idle, canSync: engine.canSync) {"))
        // Review round 3: the tracker gets what `syncNow` reports it did, not engine state read afterwards.
        XCTAssertTrue(pull.contains("pull.afterSyncNow(engine.syncNow(), journalProblem: engine.journalProblem)"))
        XCTAssertEqual(pull.components(separatedBy: "engine.syncNow()").count - 1, 1)
        let used = Set(pull.matches(of: /engine\.(\w+)/).map { String($0.output.1) })
        XCTAssertEqual(used, ["phase", "canSync", "syncNow", "journalProblem", "libraryProblem"])
        // The export wait's end is observed on Today, with the engine's own state at that moment.
        XCTAssertTrue(tab.contains(".onChange(of: engine.syncWaitsForExport) { _, waiting in\n            guard section == .today, !waiting else { return }"))
        XCTAssertTrue(tab.contains("pull.exportWaitEnded(idle: engine.phase == .idle, journalProblem: engine.journalProblem,\n                                 dropped: engine.keptTapDropped, message: engine.message)"))
        // #48 item 4: no message-text comparison decides a dropped tap.
        XCTAssertFalse(try keeperSource("TodayPullToSync.swift").contains("== SyncEngine.keptForExportMessage"))
        XCTAssertTrue(tab.contains("exportWaiting: engine.syncWaitsForExport, engineStatus: engine.syncStatusMessage)"))
        XCTAssertTrue(tab.contains("pullToSync: pullToSync, syncStatus: todaySyncStatus,"))
        let views = try keeperSource("KeeperViews.swift")
        XCTAssertTrue(views.contains("engine.syncNow()"))
    }
}
