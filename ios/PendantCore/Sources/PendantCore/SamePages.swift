import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Consecutive pages held under several Bluetooth IDs with the same session, epoch, page numbers and SHA-256. iOS gives a
/// Pendant a new Bluetooth ID on a new iPhone, so Keeper saves pages it already has again under the new ID.
///
/// For the recordings list and Private marks only. Every copy stays on disk and in the ledger, and nothing that frees or
/// acknowledges storage reads this: a copy under one ID is never evidence for another.
public struct SamePages: Hashable, Sendable {
    public let session: UInt32
    public let epoch: String
    public let first: UInt32
    public let last: UInt32
    /// Every ID that holds these bytes, sorted.
    public let devices: [String]

    public init(session: UInt32, epoch: String, first: UInt32, last: UInt32, devices: [String]) {
        self.session = session
        self.epoch = epoch
        self.first = first
        self.last = last
        self.devices = devices
    }

    /// Every verified page in `entries` that more than one ID holds, each in one run that names all of them. Worked out
    /// from the ledger's hashes each time. With one ID nothing is compared. `entries` must be sorted by Bluetooth ID,
    /// then session, epoch and page, as a recordings scan has them.
    public static func find(in entries: [LedgerEntry]) throws -> [SamePages] {
        guard entries.first?.scope.device != entries.last?.scope.device else { return [] }
        struct Sequence: Hashable { let session: UInt32; let epoch: String }
        var sequences: [Sequence: [Range<Int>]] = [:]
        var start = 0
        for end in 1...entries.count where end == entries.count || entries[end].scope != entries[start].scope {
            let scope = entries[start].scope
            sequences[Sequence(session: scope.session, epoch: scope.epoch), default: []].append(start..<end)
            start = end
        }
        var result: [SamePages] = []
        for (sequence, copies) in sequences where copies.count > 1 {
            try Task.checkCancellation()
            var next = copies.map(\.lowerBound)
            var open: [Int] = [] // Runs in `result` that may still grow.
            // A page can only repeat while two IDs still have pages.
            while case let left = copies.indices.filter({ next[$0] < copies[$0].upperBound }), left.count > 1 {
                let index = left.map { entries[next[$0]].index }.min()!
                var here = left.filter { entries[next[$0]].index == index }.map { copy in
                    defer { next[copy] += 1 }
                    return next[copy]
                }.filter { entries[$0].verified }
                open.removeAll { UInt64(result[$0].last) + 1 < UInt64(index) }
                // Different bytes under the same number are different pages.
                while let first = here.first {
                    let same = here.filter { entries[$0].sha256 == entries[first].sha256 }
                    here.removeAll(where: same.contains)
                    let devices = Set(same.map { entries[$0].scope.device }).sorted()
                    guard devices.count > 1 else { continue }
                    let run = open.first { result[$0].devices == devices }
                    let pages = SamePages(session: sequence.session, epoch: sequence.epoch,
                                          first: run.map { result[$0].first } ?? index, last: index, devices: devices)
                    if let run {
                        result[run] = pages
                    } else {
                        open.append(result.count)
                        result.append(pages)
                    }
                }
            }
        }
        return result.sorted { ($0.session, $0.epoch, $0.first, $0.devices[0]) < ($1.session, $1.epoch, $1.first, $1.devices[0]) }
    }
}

/// The Bluetooth IDs in an archive that holds some pages twice, first to last. Of identical recordings, the one whose ID
/// comes first is listed.
///
/// The list starts with each ID's earliest page file date and then the ID itself. After that IDs are only added at the
/// end, since a repair, an offload or a restore can change those dates. Problems with `file` never reach the caller: the
/// order worked out here is used until the file can be read or written. Without `file` (tests and previews), the list
/// lasts as long as this object.
public final class BluetoothIDOrder: @unchecked Sendable {
    private struct Saved: Codable {
        var schema = 1
        var ids: [String]
    }

    /// One for all, so two objects on the same file add to each other's list.
    private static let lock = NSLock()
    private let file: URL?
    private var ids: [String] = []

    public init(file: URL? = nil) { self.file = file }

    /// Every listed ID in order, those in `entries` included.
    public func order(_ entries: [LedgerEntry], root: URL) throws -> [String] {
        let devices = Set(entries.lazy.map(\.scope.device))
        let unlisted = Self.lock.withLock {
            _ = read()
            return devices.subtracting(ids)
        }
        // Outside the lock: this can look at every page file.
        let dates = unlisted.count > 1 ? try Self.firstSaved(unlisted, entries, root: root) : [:]
        return Self.lock.withLock {
            let saved = read()
            ids += unlisted.subtracting(ids).sorted { (dates[$0] ?? 0, $0) < (dates[$1] ?? 0, $1) }
            if let saved, saved != ids { write() }
            return ids
        }
    }

    /// What the file lists, now at the start of `ids`: nothing if it is missing or damaged, nil if it can't be read now,
    /// as on a locked iPhone.
    private func read() -> [String]? {
        guard let file else { return nil }
        var saved: [String] = []
        do {
            let data = try Data(contentsOf: file)
            if let list = try? JSONDecoder().decode(Saved.self, from: data), list.schema == 1 {
                for id in list.ids where !saved.contains(id) { saved.append(id) }
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
        } catch {
            return nil
        }
        ids = saved + ids.filter { !saved.contains($0) }
        return saved
    }

    /// A failed write is tried again at the next scan.
    private func write() {
        guard let file else { return }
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
        } catch {}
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
}
