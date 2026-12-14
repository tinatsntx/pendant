import Foundation
import Observation

enum PendantLinkText {
    /// Shown for anything not read: no link, a failed read, or a value that can't be right.
    static let unread = "—"
}

/// The standard Battery Service the Pendant card reads. Read-only GATT: nothing here writes to the Pendant, and
/// nothing here goes through the command channel (`KeeperCommand`, `CommandPolicy`).
enum PendantBattery {
    // pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f src/pendant_client/__init__.py:17-19
    // (BATTERY_SERVICE_UUID 0x180F, BATTERY_LEVEL_UUID 0x2A19).
    // omi@fab07e226686d94f8ae506f5f83c64de947f53b6 desktop/macos/Desktop/Sources/Bluetooth/DeviceUUIDs.swift:52-55.
    // The same UUIDs as ios/PendantProbe/App/ProbeGATT.swift.
    static let service = "180F"
    static let level = "2A19"

    /// The level as a percentage, or nil when the value can't be one.
    ///
    /// pendant-cli@5e0eace94042096a74944861cc4d60060cd3aa8f src/pendant_client/ble.py:450-455 and
    /// omi@fab07e226686d94f8ae506f5f83c64de947f53b6 desktop/macos/Desktop/Sources/Bluetooth/Connections/
    /// LimitlessDeviceConnection.swift:1029-1042 read the first byte as a 0...100 percentage.
    // UNVERIFIED: that the Pendant always returns exactly one byte, 0...100. Neither source checks length or range.
    // Fail safe as ProbeGATT does: an empty, longer or out-of-range value is no reading ("—"), never a guess.
    static func percent(_ value: Data?) -> Int? {
        guard let value, value.count == 1, let byte = value.first, byte <= 100 else { return nil }
        return Int(byte)
    }

    static func label(_ percent: Int?) -> String {
        guard let percent, (0...100).contains(percent) else { return PendantLinkText.unread }
        return "\(percent)%"
    }
}

/// Signal strength from `CBPeripheral.readRSSI()` on the open link. Reconnects use `retrievePeripherals` and skip
/// the scan, so the scan's RSSI is never available; only a live read is shown.
enum PendantSignal {
    enum Strength: String, Equatable { case strong = "Strong", fair = "Fair", weak = "Weak" }

    /// A usable reading in dBm. CoreBluetooth reports 127 when no RSSI is available; zero or anything positive,
    /// or below -127, is not a real reading either.
    static func dBm(_ rssi: Int?) -> Int? {
        guard let rssi, (-127 ... -1).contains(rssi) else { return nil }
        return rssi
    }

    /// Display bands only, not a protocol detail.
    static func strength(_ rssi: Int?) -> Strength? {
        guard let value = dBm(rssi) else { return nil }
        if value >= -65 { return .strong }
        if value >= -80 { return .fair }
        return .weak
    }

    static func label(_ rssi: Int?) -> String {
        guard let value = dBm(rssi), let strength = strength(value) else { return PendantLinkText.unread }
        return "\(strength.rawValue) (\u{2212}\(-value) dBm)"
    }
}

/// Permission for the visible card only. A download must still be on the same physical link when a
/// discovery callback arrives. A standby permission cannot authorize reads on an attempt.
enum PendantLinkAccess: Equatable {
    case blocked
    case standby
    case receiving(recorder: UUID, generation: UUID)
}

/// During a download sample less often to leave the link to the page stream.
struct PendantLinkSchedule: Equatable {
    static let tick: TimeInterval = 5
    static let signalInterval: TimeInterval = 5
    static let batteryInterval: TimeInterval = 60
    static let downloadSignalInterval: TimeInterval = 15
    static let downloadBatteryInterval: TimeInterval = 120

    struct Due: Equatable {
        var signal: Bool
        var battery: Bool
        static let nothing = Due(signal: false, battery: false)
    }

    static func due(now: Date, connected: Bool, access: PendantLinkAccess, lastSignal: Date?, lastBattery: Date?) -> Due {
        guard connected, access != .blocked else { return .nothing }
        // A small allowance so a tick that fires a moment early still reads.
        let slack: TimeInterval = 0.5
        func elapsed(_ last: Date?, _ interval: TimeInterval) -> Bool {
            guard let last else { return true }
            return now.timeIntervalSince(last) >= interval - slack || now < last
        }
        return Due(signal: elapsed(lastSignal, access == .standby ? signalInterval : downloadSignalInterval),
                   battery: elapsed(lastBattery, access == .standby ? batteryInterval : downloadBatteryInterval))
    }
}

/// The radio's own fence for every battery and signal GATT operation, including the follow-up steps that run from
/// callbacks (characteristic discovery, the level read). Neither path may overlap a write, Pendant
/// discovery, drain or disconnect. A download additionally needs a live subscription on the approved link.
enum PendantLinkFence {
    static func open(closing: Bool, draining: Bool, standby: Bool, engineAttempt: Bool, unansweredWrites: Int,
                     pendantDiscoveries: Int, connected: Bool, access: PendantLinkAccess, recorder: UUID,
                     generation: UUID?, subscribed: Bool) -> Bool {
        guard !closing, !draining, unansweredWrites == 0, pendantDiscoveries == 0, connected else { return false }
        switch access {
        case .blocked: return false
        case .standby: return standby && !engineAttempt
        case .receiving(let id, let attempt):
            return !standby && engineAttempt && subscribed && id == recorder && attempt == generation
        }
    }
}

/// How `KeeperBluetooth` routes a `didDiscoverServices` callback once a battery discovery can be outstanding.
/// CoreBluetooth does not say which `discoverServices` call a callback answers, so the route is decided from what
/// is outstanding and what the peripheral now lists.
///
/// The Pendant-service path keeps its old behaviour whenever no battery discovery is outstanding: proceed with
/// exactly one Pendant service and no error, fail otherwise.
///
/// A battery discovery is issued only through the radio's fence, which requires no Pendant discovery outstanding
/// (`PendantLinkFence`). So when both are outstanding, the battery's was asked first, and the first callback is
/// the battery's, whatever `p.services` lists (a restored peripheral may already list the Pendant service). It
/// never moves Pendant setup forward or fails it; the Pendant's own callback follows under the old rule, with its
/// own error.
// UNVERIFIED: that CoreBluetooth answers one peripheral's `discoverServices` calls in the order they were made
// (ATT allows one outstanding request per bearer, but Apple does not document the callback order). Fail-safe if
// not: a Pendant callback taken for the battery's moves nothing forward (the battery path is fenced while a
// Pendant discovery is outstanding), and the battery's callback, taken for the Pendant's, proceeds only if the
// peripheral lists exactly one Pendant service and reports no error, as on main; otherwise it fails the attempt.
enum PendantServiceDiscovery {
    enum Route: Equatable {
        /// Continue Pendant GATT setup (discover its characteristics), as before.
        case pendant
        /// Fail the connection, as before.
        case pendantFailed
        /// Battery only: read its level, or show "—". Never an engine event.
        case battery
        /// Nothing was asked: drop it.
        case ignore
    }

    static func route(awaitingPendant: Bool, awaitingBattery: Bool, foundPendant: Bool, failed: Bool) -> Route {
        switch (awaitingPendant, awaitingBattery) {
        case (true, false): return !failed && foundPendant ? .pendant : .pendantFailed
        case (true, true): return .battery
        case (false, true): return .battery
        case (false, false): return .ignore
        }
    }
}

/// What the Pendant card shows: battery and signal from the open link, "—" for anything not read. Reset whenever
/// the link closes. Owned by `KeeperBluetooth`, which alone fills it.
@MainActor
@Observable
final class PendantLinkStatus {

    private enum Sample: Equatable {
        case waiting, pending(Date), finished

        func expired(at now: Date) -> Bool {
            guard case .pending(let started) = self else { return false }
            return now < started || now.timeIntervalSince(started) >= PendantLinkSchedule.tick
        }

        func display(_ label: String, connected: Bool) -> String {
            guard connected, label == PendantLinkText.unread else { return label }
            switch self {
            case .waiting: return "Waiting"
            case .pending: return "Reading…"
            case .finished: return "Unavailable"
            }
        }
    }
    private var signalSample = Sample.waiting
    private var batterySample = Sample.waiting
    private(set) var connected = false
    private(set) var batteryPercent: Int?
    private(set) var rssi: Int?
    @ObservationIgnored private var lastSignalRequest: Date?
    @ObservationIgnored private var lastBatteryRequest: Date?
    /// Installed only by the active card. The radio asks again for each step of a battery read.
    @ObservationIgnored var readAccess: @MainActor () -> PendantLinkAccess = { .blocked }
    /// Set by the radio: read signal and/or battery now, if the link is still open.
    /// Returns what it actually started; a read the radio's fence refused is retried on the next tick.
    @ObservationIgnored var request: (@MainActor (PendantLinkSchedule.Due) -> PendantLinkSchedule.Due)?

    var batteryLabel: String { connected ? PendantBattery.label(batteryPercent) : PendantLinkText.unread }
    var signalLabel: String { connected ? PendantSignal.label(rssi) : PendantLinkText.unread }
    var displayedBattery: String { batterySample.display(batteryLabel, connected: connected) }
    var displayedSignal: String { signalSample.display(signalLabel, connected: connected) }

    func tick(now: Date = Date()) {
        // A missing callback must not freeze an earlier value. Retry at the ordinary cadence.
        if signalSample.expired(at: now) { signal(nil) }
        if batterySample.expired(at: now) { battery(nil) }
        let due = PendantLinkSchedule.due(now: now, connected: connected, access: readAccess(),
                                          lastSignal: lastSignalRequest, lastBattery: lastBatteryRequest)
        guard due != .nothing, let request else { return }
        // Only a read the radio started waits out its interval.
        let started = request(due)
        if due.signal, started.signal {
            lastSignalRequest = now
            signalSample = .pending(now)
        }
        if due.battery, started.battery {
            lastBatteryRequest = now
            batterySample = .pending(now)
        }
    }

    func linked() {
        guard !connected else { return }
        connected = true
        batteryPercent = nil
        rssi = nil
        lastSignalRequest = nil
        lastBatteryRequest = nil
    }

    func closed() {
        connected = false
        batterySample = .waiting
        signalSample = .waiting
        batteryPercent = nil
        rssi = nil
        lastSignalRequest = nil
        lastBatteryRequest = nil
    }

    /// A battery read finished: the raw value, or nil for an error or a missing service.
    func battery(_ value: Data?) {
        guard connected else { return }
        batterySample = .finished
        batteryPercent = PendantBattery.percent(value)
    }

    /// A signal read finished: the RSSI, or nil for an error.
    func signal(_ value: Int?) {
        guard connected else { return }
        signalSample = .finished
        rssi = PendantSignal.dBm(value)
    }
}
