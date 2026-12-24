import PendantCore

extension RecordingIndex.Snapshot {
    /// Marks each recording whose audio is all, byte for byte, in listed recordings under earlier Bluetooth IDs. Nothing is
    /// removed or changed, and a recording that repeats only in part is not marked. `order` holds every ID.
    mutating func markDuplicates(order: [String]) throws {
        struct Page: Hashable { let session: UInt32; let epoch: String; let index: UInt32 }
        struct Audio { let sha256: String; let packets: Range<Int>; let hasTrustedDate: Bool; let inICloudDrive: Bool }
        // Only recordings are listed here, so a page the scan couldn't read never stands in for a good copy.
        var listed: [Page: [Audio]] = [:]
        func page(_ slice: PageSlice) -> Page {
            Page(session: slice.entry.scope.session, epoch: slice.entry.scope.epoch, index: slice.entry.index)
        }
        func isCovered(_ recording: Recording) -> Bool {
            recording.slices.allSatisfy { slice in
                let same = (listed[page(slice)] ?? []).filter {
                    $0.sha256 == slice.entry.sha256 && $0.packets.overlaps(slice.packets)
                }
                // A copy with a date isn't given up for one without.
                if recording.hasTrustedDate, same.contains(where: { !$0.hasTrustedDate }) { return false }
                // Nor one on this iPhone for one in iCloud Drive, which isn't transcribed automatically or played offline.
                if !recording.inICloudDrive, same.contains(where: \.inICloudDrive) { return false }
                var covered = slice.packets.lowerBound
                for audio in same.sorted(by: { $0.packets.lowerBound < $1.packets.lowerBound }) where audio.packets.lowerBound <= covered {
                    covered = max(covered, audio.packets.upperBound)
                }
                return covered >= slice.packets.upperBound
            }
        }
        let byDevice = Dictionary(grouping: recordings, by: \.scope.device)
        for device in order {
            try Task.checkCancellation()
            let copies = Set((byDevice[device] ?? []).lazy.filter(isCovered).map(\.id))
            duplicates.formUnion(copies)
            guard device != order.last else { return }
            for recording in byDevice[device] ?? [] where !copies.contains(recording.id) {
                for slice in recording.slices {
                    listed[page(slice), default: []].append(Audio(sha256: slice.entry.sha256, packets: slice.packets,
                                                                  hasTrustedDate: recording.hasTrustedDate,
                                                                  inICloudDrive: recording.inICloudDrive))
                }
            }
        }
    }
}
