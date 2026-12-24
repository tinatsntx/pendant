import Foundation

/// Audio saved again under another Bluetooth ID, byte for byte. Keeper shows the copy saved first and hides the others
/// (`PendantCore.SamePages`), but a Private mark on any copy counts for all of them, whichever is shown.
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

    /// Whether a transcript was made from a hidden copy: any page it is known to cover is one. Its words belong to the
    /// copy that is shown.
    public func hides(recordingID id: String, revision: String?) -> Bool {
        guard !runs.isEmpty, let source = TranscriptSource.checked(recordingID: id, audio: nil, revision: revision, span: nil, version: nil)
        else { return false }
        return runs.contains { $0.hiddenDevice == source.range.device && Self.part(of: source.range, in: $0, on: $0.hiddenDevice) != nil }
    }

    /// The ID a recording has under the Bluetooth ID that is shown, if its first page is a hidden copy.
    public func shownID(for id: String) -> String? {
        guard !runs.isEmpty, let start = RecordingRange(recordingID: id),
              let run = runs.first(where: { $0.hiddenDevice == start.device && Self.part(of: start, in: $0, on: $0.hiddenDevice) != nil })
        else { return nil }
        return run.shown.device + id.dropFirst(start.device.count)
    }

    private static func part(of range: RecordingRange, in run: Run, on device: String) -> RecordingRange? {
        guard range.session == run.shown.session, range.epoch == run.shown.epoch else { return nil }
        let start = max(range.start, run.shown.start), end = min(range.end, run.shown.end)
        return start < end ? RecordingRange(device: device, session: range.session, epoch: range.epoch, start: start, end: end) : nil
    }
}
