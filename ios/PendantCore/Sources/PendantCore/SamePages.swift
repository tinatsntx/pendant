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
public struct SamePages: Codable, Hashable, Sendable {
    public let session: UInt32
    public let epoch: String
    public let first: UInt32
    public let last: UInt32
    /// The Bluetooth ID whose copy was saved first.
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

    /// The parts of `gap` that aren't in this ID's hidden copies: a hidden page is saved, so it isn't missing.
    public static func missing(_ gap: ClosedRange<UInt32>, in scope: PageScope, hidden runs: [SamePages]) -> [ClosedRange<UInt32>] {
        var result: [ClosedRange<UInt32>] = []
        var next = gap.lowerBound
        let here = runs.filter {
            $0.hidden == scope.device && $0.session == scope.session && $0.epoch == scope.epoch
                && $0.first <= gap.upperBound && $0.last >= gap.lowerBound
        }
        for run in here.sorted(by: { $0.first < $1.first }) {
            if run.first > next { result.append(next...(run.first - 1)) }
            guard run.last < gap.upperBound else { return result }
            next = max(next, run.last + 1)
        }
        result.append(next...gap.upperBound)
        return result
    }

    fileprivate static func inOrder(_ lhs: SamePages, _ rhs: SamePages) -> Bool {
        (lhs.session, lhs.epoch, lhs.shown, lhs.hidden, lhs.first, lhs.last)
            < (rhs.session, rhs.epoch, rhs.shown, rhs.hidden, rhs.first, rhs.last)
    }

    /// The same pages as the fewest runs, in a fixed order.
    fileprivate static func merged(_ runs: [SamePages]) -> [SamePages] {
        var result: [SamePages] = []
        for run in runs.sorted(by: inOrder) {
            if let last = result.last, last.session == run.session, last.epoch == run.epoch, last.shown == run.shown,
               last.hidden == run.hidden, UInt64(run.first) <= UInt64(last.last) + 1 {
                result[result.count - 1] = SamePages(session: run.session, epoch: run.epoch, first: last.first,
                                                     last: max(last.last, run.last), shown: run.shown, hidden: run.hidden)
            } else {
                result.append(run)
            }
        }
        return result
    }
}

/// Finds pages saved under more than one Bluetooth ID, and picks the copy to show: the one saved first.
///
/// The ledger holds no save time and its order changes between launches, so the first decision for a page compares file
/// dates: the earlier of the page file's and its lookup file's, then the ID itself if they are equal. A ledger repair,
/// an offload or a restore can change those dates, so each decision is kept in `file` and never made again. Without
/// `file` (tests and previews), decisions last as long as this object.
public final class SamePageFilter: @unchecked Sendable {
    public struct Result: Sendable {
        /// Offsets, in the entries given, of the copies not to show.
        public var hidden = IndexSet()
        public var runs: [SamePages] = []
    }

    private struct Saved: Codable {
        var schema = 1
        var runs: [SamePages]
    }

    private let file: URL?
    /// Held for a whole decision, so a scan and the archive's counts can't pick different copies.
    private let deciding = NSLock()
    /// Guards `decided` alone, so a screen reading the decisions never waits for a scan.
    private let lock = NSLock()
    private var decided: [SamePages]?
    private var needsSave = false

    public init(file: URL? = nil) { self.file = file }

    /// Every decision so far, for readers without the ledger's entries. Throws while the file can't be read, as when the
    /// iPhone is locked.
    public func decisions() throws -> [SamePages] {
        try lock.withLock { try load() }
    }

    /// Entries may come in any order, and only verified ones are matched. With one Bluetooth ID nothing is read,
    /// compared or written.
    public func find(in entries: [LedgerEntry], root: URL) throws -> Result {
        guard let device = entries.first?.scope.device, entries.contains(where: { $0.scope.device != device }) else {
            return Result()
        }
        return try deciding.withLock { try decide(entries, root: root) }
    }

    private struct Sequence: Hashable { let session: UInt32; let epoch: String }

    private func decide(_ entries: [LedgerEntry], root: URL) throws -> Result {
        var offsets: [PageScope: [Int]] = [:]
        var start = 0
        while start < entries.count {
            let scope = entries[start].scope
            var end = start + 1
            while end < entries.count, entries[end].scope == scope { end += 1 }
            offsets[scope, default: []].append(contentsOf: (start..<end).filter { entries[$0].verified })
            start = end
        }
        let groups = Dictionary(grouping: offsets.keys) { Sequence(session: $0.session, epoch: $0.epoch) }
            .filter { $0.value.count > 1 }
        guard !groups.isEmpty else { return Result() }
        let earlier = try decisions()
        let known = Dictionary(grouping: earlier) { Sequence(session: $0.session, epoch: $0.epoch) }

        var hidden: [Int] = []
        var found: [SamePages] = []
        for (sequence, scopes) in groups {
            let copies = scopes.sorted { $0.device < $1.device }.map { scope in
                let list = offsets[scope]!
                let sorted = zip(list, list.dropFirst()).allSatisfy { entries[$0].index <= entries[$1].index }
                return sorted ? list : list.sorted { entries[$0].index < entries[$1].index }
            }
            try match(copies, entries: entries, known: (known[sequence] ?? []).sorted { $0.first < $1.first },
                      root: root, hidden: &hidden, found: &found)
        }
        let result = Result(hidden: IndexSet(hidden), runs: SamePages.merged(found))
        let all = SamePages.merged(earlier + result.runs)
        if all != earlier {
            lock.withLock { decided = all }
            needsSave = true
        }
        save(all)
        return result
    }

    /// Walks one sequence's copies, each in page order, together.
    private func match(_ copies: [[Int]], entries: [LedgerEntry], known: [SamePages], root: URL,
                       hidden: inout [Int], found: inout [SamePages]) throws {
        var positions = copies.map(\.startIndex)
        var open: [[String]: Int] = [:]
        var active: [SamePages] = []
        var nextKnown = 0
        var steps = 0
        while true {
            steps += 1
            if steps.isMultiple(of: 4096) { try Task.checkCancellation() }
            var index: UInt32?
            var remaining = 0
            for (copy, position) in positions.enumerated() where position < copies[copy].count {
                remaining += 1
                index = min(index ?? .max, entries[copies[copy][position]].index)
            }
            // A page can only repeat while two IDs still have pages.
            guard let index, remaining > 1 else { return }
            var here: [Int] = []
            for copy in copies.indices {
                while positions[copy] < copies[copy].count, entries[copies[copy][positions[copy]]].index == index {
                    here.append(copies[copy][positions[copy]])
                    positions[copy] += 1
                }
            }
            guard here.count > 1 else { continue }
            while nextKnown < known.count, known[nextKnown].first <= index {
                active.append(known[nextKnown])
                nextKnown += 1
            }
            active.removeAll { $0.last < index }

            // Different bytes under the same number are different pages: both are shown.
            while let first = here.first {
                let same = here.filter { entries[$0].sha256 == entries[first].sha256 }
                here.removeAll { same.contains($0) }
                let devices = same.map { entries[$0].scope.device }
                guard Set(devices).count > 1 else { continue }
                let shown = active.first { devices.contains($0.shown) && devices.contains($0.hidden) }?.shown
                    ?? firstSaved(same.map { entries[$0] }, root: root)
                for offset in same where entries[offset].scope.device != shown {
                    let device = entries[offset].scope.device
                    hidden.append(offset)
                    if let run = open[[shown, device]], UInt64(found[run].last) + 1 >= UInt64(index) {
                        found[run] = SamePages(session: found[run].session, epoch: found[run].epoch, first: found[run].first,
                                               last: index, shown: shown, hidden: device)
                    } else {
                        open[[shown, device]] = found.count
                        found.append(SamePages(session: entries[offset].scope.session, epoch: entries[offset].scope.epoch,
                                               first: index, last: index, shown: shown, hidden: device))
                    }
                }
            }
        }
    }

    private func firstSaved(_ entries: [LedgerEntry], root: URL) -> String {
        entries.map { entry in
            // Offloading removes the page file, and a ledger repair rewrites the lookup file. Neither makes a date earlier.
            let lookup = "ledger/index/\(entry.scope.directoryName)/\(entry.index).json"
            return (date: min(Self.modified(root.path + "/" + entry.rawPath), Self.modified(root.path + "/" + lookup)),
                    device: entry.scope.device)
        }.min { ($0.date, $0.device) < ($1.date, $1.device) }!.device
    }

    private static func modified(_ path: String) -> Double {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .infinity }
        #if canImport(Darwin)
        return Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
        #else
        return Double(info.st_mtim.tv_sec) + Double(info.st_mtim.tv_nsec) / 1e9
        #endif
    }

    private func load() throws -> [SamePages] {
        if let decided { return decided }
        var runs: [SamePages] = []
        if let file {
            do {
                let data = try Data(contentsOf: file)
                // A damaged file is replaced by decisions made again from the dates.
                if let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.schema == 1 {
                    runs = saved.runs.filter { $0.first <= $0.last && $0.shown != $0.hidden }
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {}
        }
        decided = runs
        return runs
    }

    /// A full disk must not hide the recordings list, so a failed save is tried again at the next scan.
    private func save(_ runs: [SamePages]) {
        guard needsSave, let file else { return }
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
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(Saved(runs: runs)).write(to: file, options: options)
            needsSave = false
        } catch {}
    }
}
