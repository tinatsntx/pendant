import PendantCore

extension RecordingIndex.Snapshot {
    /// Marks each recording that one listed recording under an earlier Bluetooth ID holds in full, byte for byte. Nothing is
    /// removed or changed, and a recording that repeats only in part is not marked. `order` holds every ID.
    ///
    /// It must be a single recording: that one is at least as long, so skipping short clips never leaves out the audio.
    mutating func markDuplicates(order: [String]) throws {
        struct Page: Hashable { let session: UInt32; let epoch: String; let index: UInt32 }
        // `inICloudDrive` looks at every page, so it is asked once for each recording.
        struct Kept { let recording: Recording; let inICloudDrive: Bool }
        // Only recordings are listed here, so a page the scan couldn't read never stands in for a good copy.
        var kept: [Kept] = []
        var holders: [Page: [Int]] = [:]
        func page(_ slice: PageSlice) -> Page {
            Page(session: slice.entry.scope.session, epoch: slice.entry.scope.epoch, index: slice.entry.index)
        }
        func isHeld(_ copy: Recording) -> Bool {
            guard let candidates = holders[page(copy.slices[0])] else { return false }
            let isOnThisIPhone = !copy.inICloudDrive
            return candidates.contains { candidate in
                let original = kept[candidate]
                // A copy with a date isn't given up for one without. Nor is one on this iPhone for one in iCloud Drive,
                // which isn't transcribed automatically or played offline.
                if copy.hasTrustedDate && !original.recording.hasTrustedDate || isOnThisIPhone && original.inICloudDrive { return false }
                // A recording holds consecutive pages, so the same pages follow the first shared one.
                let slices = original.recording.slices.dropFirst(Int(copy.firstIndex - original.recording.firstIndex))
                return slices.count >= copy.slices.count && zip(slices, copy.slices).allSatisfy {
                    $0.entry.index == $1.entry.index && $0.entry.sha256 == $1.entry.sha256
                        && $0.packets.lowerBound <= $1.packets.lowerBound && $0.packets.upperBound >= $1.packets.upperBound
                }
            }
        }
        let byDevice = Dictionary(grouping: recordings, by: \.scope.device)
        for device in order {
            try Task.checkCancellation()
            let copies = Set((byDevice[device] ?? []).lazy.filter(isHeld).map(\.id))
            duplicates.formUnion(copies)
            guard device != order.last else { return }
            for recording in byDevice[device] ?? [] where !copies.contains(recording.id) {
                for slice in recording.slices { holders[page(slice), default: []].append(kept.count) }
                kept.append(Kept(recording: recording, inICloudDrive: recording.inICloudDrive))
            }
        }
    }
}
