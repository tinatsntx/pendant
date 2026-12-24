import Foundation

/// Audio saved again under another Bluetooth ID, byte for byte, as one scan found it. Keeper shows one copy and hides the
/// others (`PendantCore.SamePages`), but a Private mark on any copy counts for all of them, whichever is shown.
public struct SameAudio: Sendable, Equatable {
    public struct Run: Sendable, Equatable {
        /// Whole pages, under the Bluetooth ID whose copy is shown.
        public var shown: RecordingRange
        /// The Bluetooth ID holding the hidden copy of the same positions.
        public var hiddenDevice: String

        public init(shown: RecordingRange, hiddenDevice: String) {
            self.shown = shown
            self.hiddenDevice = hiddenDevice
        }
    }

    private let runs: [Run]

    public init(_ runs: [Run] = []) { self.runs = runs }

    public var isEmpty: Bool { runs.isEmpty }

    /// The same audio under every other Bluetooth ID that holds any of `range`. Identical pages hold identical packets,
    /// so positions carry over unchanged.
    public func copies(of range: RecordingRange) -> [RecordingRange] {
        guard !runs.isEmpty else { return [] }
        let shown = [range] + runs.compactMap { run in
            run.hiddenDevice == range.device ? Self.part(of: range, in: run, on: run.shown.device) : nil
        }
        let hidden = shown.flatMap { part in
            runs.compactMap { $0.shown.device == part.device ? Self.part(of: part, in: $0, on: $0.hiddenDevice) : nil }
        }
        return (shown + hidden).filter { $0.device != range.device }
    }

    private static func part(of range: RecordingRange, in run: Run, on device: String) -> RecordingRange? {
        guard range.session == run.shown.session, range.epoch == run.shown.epoch else { return nil }
        let start = max(range.start, run.shown.start), end = min(range.end, run.shown.end)
        return start < end ? RecordingRange(device: device, session: range.session, epoch: range.epoch, start: start, end: end) : nil
    }
}
