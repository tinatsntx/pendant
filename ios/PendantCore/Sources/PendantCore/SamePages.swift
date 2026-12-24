import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Consecutive pages saved under two Bluetooth IDs with the same session, epoch, page numbers and SHA-256. iOS gives a
/// Pendant a new Bluetooth ID on a new iPhone, so Keeper saves pages it already has again under the new ID.
///
/// This decides only what the owner sees. Both copies stay on disk and in the ledger, and nothing that frees or
/// acknowledges storage reads it: a copy under one ID is never evidence for the other.
public struct SamePages: Hashable, Sendable {
    public let session: UInt32
    public let epoch: String
    public let first: UInt32
    public let last: UInt32
    /// The Bluetooth ID whose copy is shown: of all those holding these bytes, the first in `BluetoothIDOrder`.
    public let shown: String
    public let hidden: String

    public init(session: UInt32, epoch: String, first: UInt32, last: UInt32, shown: String, hidden: String) {
        self.session = session
        self.epoch = epoch
        self.first = first
        self.last = last
        self.shown = shown
        self.hidden = hidden
    }

    /// Takes out of `entries`, sorted by scope and then page, each verified page that an earlier Bluetooth ID also holds,
    /// and says which. Worked out from the ledger's hashes every time. With one ID nothing is compared, read or written.
    public static func hideCopies(in entries: inout [LedgerEntry], order: BluetoothIDOrder, root: URL) throws -> [SamePages] {
        guard let first = entries.first, let last = entries.last, first.scope.device != last.scope.device else { return [] }
        var slices: [Range<Int>] = []
        var start = 0
        for end in 1...entries.count where end == entries.count || entries[end].scope != entries[start].scope {
            slices.append(start..<end)
            start = end
        }
        let ids = try order.order(entries, root: root)
        let rank = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        struct Sequence: Hashable { let session: UInt32; let epoch: String }
        let sequences = Dictionary(grouping: slices) {
            Sequence(session: entries[$0.lowerBound].scope.session, epoch: entries[$0.lowerBound].scope.epoch)
        }

        var hidden = [Bool](repeating: false, count: entries.count)
        var runs: [SamePages] = []
        for copies in sequences.values where copies.count > 1 {
            let copies = copies.sorted { rank[entries[$0.lowerBound].scope.device]! < rank[entries[$1.lowerBound].scope.device]! }
            for later in copies.indices.dropFirst() {
                // Earliest first, so the copy that matches is one that is shown.
                for earlier in copies[..<later] {
                    try Task.checkCancellation()
                    var kept = earlier.lowerBound, copy = copies[later].lowerBound
                    var open: ClosedRange<UInt32>?
                    func close() {
                        guard let open else { return }
                        let scope = entries[copies[later].lowerBound].scope
                        runs.append(SamePages(session: scope.session, epoch: scope.epoch, first: open.lowerBound, last: open.upperBound,
                                              shown: entries[earlier.lowerBound].scope.device, hidden: scope.device))
                    }
                    while kept < earlier.upperBound, copy < copies[later].upperBound {
                        let index = entries[copy].index
                        if entries[kept].index < index { kept += 1; continue }
                        // Different bytes under the same number are different pages: both are shown.
                        if entries[kept].index == index, !hidden[copy], entries[kept].verified, entries[copy].verified,
                           entries[kept].sha256 == entries[copy].sha256 {
                            hidden[copy] = true
                            if let run = open, UInt64(run.upperBound) + 1 == UInt64(index) {
                                open = run.lowerBound...index
                            } else {
                                close()
                                open = index...index
                            }
                        }
                        copy += 1
                    }
                    close()
                }
            }
        }
        if !runs.isEmpty { entries = zip(entries, hidden).compactMap { $1 ? nil : $0 } }
        return runs.sorted {
            ($0.session, $0.epoch, $0.hidden, $0.first, $0.shown) < ($1.session, $1.epoch, $1.hidden, $1.first, $1.shown)
        }
    }

    /// The parts of `gap` that aren't in this ID's hidden copies: a hidden page is saved, so it isn't missing. `runs` are
    /// in the order `hideCopies` gives.
    public static func missing(_ gap: ClosedRange<UInt32>, in scope: PageScope, hidden runs: [SamePages]) -> [ClosedRange<UInt32>] {
        let here = (scope.session, scope.epoch, scope.device)
        var low = 0, high = runs.count
        while low < high {
            let middle = (low + high) / 2, run = runs[middle], place = (run.session, run.epoch, run.hidden)
            if place < here || (place == here && run.last < gap.lowerBound) { low = middle + 1 } else { high = middle }
        }
        var result: [ClosedRange<UInt32>] = []
        var next = gap.lowerBound
        for run in runs[low...] {
            guard (run.session, run.epoch, run.hidden) == here, run.first <= gap.upperBound else { break }
            if run.first > next { result.append(next...(run.first - 1)) }
            guard run.last < gap.upperBound else { return result }
            next = run.last + 1
        }
        result.append(next...gap.upperBound)
        return result
    }
}

/// The Bluetooth IDs in the archive, first to last. Of identical pages, the copy whose ID comes first is shown.
///
/// The list is made once the archive holds a second ID, by each ID's earliest page file date and then the ID itself.
/// After that IDs are only added at the end, since a repair, an offload or a restore can change those dates. Problems
/// with `file` never reach the caller: the order worked out here is used until the file can be read or written. Without
/// `file` (tests and previews), the list lasts as long as this object.
public final class BluetoothIDOrder: @unchecked Sendable {
    private struct Saved: Codable {
        var schema = 1
        var ids: [String]
    }

    private let file: URL?
    private let lock = NSLock()
    private var ids: [String] = []
    /// The file was read, or there is none worth keeping.
    private var loaded = false
    private var needsSave = false

    public init(file: URL? = nil) { self.file = file }

    /// `devices` in order, without touching any page. `settled` is false while the order could still change: an ID isn't
    /// listed yet, or the file couldn't be read or saved.
    public func current(_ devices: Set<String>) -> (ids: [String], settled: Bool) {
        lock.withLock {
            load()
            let unlisted = devices.subtracting(ids)
            return (ids.filter(devices.contains) + unlisted.sorted(), unlisted.isEmpty && loaded && !needsSave)
        }
    }

    /// Every ID in order, once those in `entries` are listed.
    func order(_ entries: [LedgerEntry], root: URL) throws -> [String] {
        let devices = Set(entries.lazy.map(\.scope.device))
        let unlisted = lock.withLock {
            load()
            return devices.subtracting(ids)
        }
        // Outside the lock: this can look at every page file, and the archive's counts must not wait for it.
        let dates = unlisted.count > 1 ? try Self.firstSaved(unlisted, entries, root: root) : [:]
        return lock.withLock {
            for id in unlisted.sorted(by: { (dates[$0] ?? 0, $0) < (dates[$1] ?? 0, $1) }) where !ids.contains(id) {
                ids.append(id)
                needsSave = true
            }
            save()
            return ids
        }
    }

    private static func firstSaved(_ devices: Set<String>, _ entries: [LedgerEntry], root: URL) throws -> [String: Double] {
        var dates = Dictionary(uniqueKeysWithValues: devices.map { ($0, Double.infinity) })
        for (offset, entry) in entries.enumerated() {
            if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
            guard let earliest = dates[entry.scope.device] else { continue }
            // An offloaded page's file is gone, but its lookup file stays.
            let date = modified(root.path + "/" + entry.rawPath)
                ?? modified(root.path + "/ledger/index/\(entry.scope.directoryName)/\(entry.index).json")
            if let date, date < earliest { dates[entry.scope.device] = date }
        }
        return dates
    }

    private static func modified(_ path: String) -> Double? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        #else
        return Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9
        #endif
    }

    private func load() {
        guard !loaded else { return }
        var saved: [String] = []
        if let file {
            do {
                let data = try Data(contentsOf: file)
                // A damaged file is made again from the dates.
                if let read = try? JSONDecoder().decode(Saved.self, from: data), read.schema == 1 {
                    for id in read.ids where !saved.contains(id) { saved.append(id) }
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            } catch {
                return // A locked iPhone, for example. Tried again next time.
            }
        }
        // What was worked out while the file couldn't be read follows what it says.
        let added = ids.filter { !saved.contains($0) }
        ids = saved + added
        needsSave = !added.isEmpty
        loaded = true
    }

    private func save() {
        guard loaded, needsSave else { return }
        guard let file else { needsSave = false; return }
        do {
            let folder = file.deletingLastPathComponent()
            #if os(iOS)
            let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUnlessOpen]
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
            #else
            let protection: [FileAttributeKey: Any]? = nil
            let options: Data.WritingOptions = .atomic
            #endif
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: protection)
            }
            try JSONEncoder().encode(Saved(ids: ids)).write(to: file, options: options)
            needsSave = false
        } catch {} // Tried again at the next scan.
    }
}
