import Foundation

/// Audio saved again under another Bluetooth ID, byte for byte, as one scan found it (`PendantCore.SamePages`). A Private
/// mark on any copy counts for all of them, whether or not the copies are in the recordings list.
public struct SameAudio: Sendable, Equatable {
    public struct Run: Sendable, Equatable {
        /// Whole pages, under any one of `devices`.
        public var pages: RecordingRange
        /// Every Bluetooth ID that holds them, so one run is enough to reach every copy of a page.
        public var devices: [String]

        public init(pages: RecordingRange, devices: [String]) {
            self.pages = pages
            self.devices = devices
        }
    }

    private let runs: [Run]

    public init(_ runs: [Run] = []) { self.runs = runs }

    public var isEmpty: Bool { runs.isEmpty }

    /// The same audio under every other Bluetooth ID that holds any of `range`. Identical pages hold identical packets,
    /// so positions carry over unchanged.
    public func copies(of range: RecordingRange) -> [RecordingRange] {
        runs.flatMap { run -> [RecordingRange] in
            let start = max(range.start, run.pages.start), end = min(range.end, run.pages.end)
            guard start < end, range.session == run.pages.session, range.epoch == run.pages.epoch,
                  run.devices.contains(range.device) else { return [] }
            return run.devices.filter { $0 != range.device }.map {
                RecordingRange(device: $0, session: range.session, epoch: range.epoch, start: start, end: end)
            }
        }
    }
}
