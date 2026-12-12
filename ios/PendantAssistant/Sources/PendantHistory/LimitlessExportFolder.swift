import Foundation

/// Why an export folder cannot be read at all.
public enum HistoryFolderError: Error, Sendable, Equatable, LocalizedError {
    /// The path is not a folder, or is a link to one.
    case notAFolder
    /// The folder has neither `lifelogs` nor `audio`, so it is not an `api_export.py` folder.
    case notAnExport
    /// The folder or one of its two top-level folders could not be read.
    case unreadable
    /// More day folders than the limit.
    case tooManyDays

    public var errorDescription: String? {
        switch self {
        case .notAFolder: "That isn't a folder Keeper can read."
        case .notAnExport: "That folder isn't a Limitless export: it has no lifelogs or audio folder."
        case .unreadable: "The folder could not be read."
        case .tooManyDays: "The export has more days than Keeper imports at once."
        }
    }
}

/// An audio window the export says it saved, with every saved file recorded for it, newest record first.
/// The first one that verifies is used (`HistoryAudioVault.store`).
public struct HistoryAudioWindow: Sendable, Equatable {
    public var startMilliseconds: Int64
    public var endMilliseconds: Int64
    public var candidates: [Candidate]

    public struct Candidate: Sendable, Equatable {
        /// The file's name in its day's audio folder.
        public var fileName: String
        public var bytes: Int64
        /// The SHA-256 the export recorded for it.
        public var digest: String
    }

    public var start: Date { Date(timeIntervalSince1970: Double(startMilliseconds) / 1000) }
    public var end: Date { Date(timeIntervalSince1970: Double(endMilliseconds) / 1000) }
}

/// Everything one export day holds, read and checked.
public struct HistoryDayBatch: Sendable {
    public var day: String
    public var state: HistoryDayState
    /// The time zone of the day's `_complete.json`, when it has one.
    public var timeZone: String?
    /// The day's lifelogs, in page order, each once. Empty unless the state is complete, incomplete or
    /// truncated.
    public var entries: [HistoryEntry]
    public var windows: [HistoryAudioWindow]
    public var emptyWindows: Int
    public var problems: [HistoryProblem]
}

/// A folder written by `api_export.py`, opened for reading only (format notes in `HistoryFormat.swift`).
///
/// Nothing here writes, renames or removes anything in the folder. Every file and folder is opened by
/// descriptor without following links (`HistoryReadFolder`), and every read is capped (`HistoryLimits`),
/// so a large export is read one day at a time and one page at a time, and a file of any size can't be
/// read whole into memory. A day is read only when asked for (`readDay`), so the history store keeps at
/// most one day in memory.
public struct LimitlessExportFolder: Sendable {
    /// The folder's resolved path.
    public let root: URL
    public let limits: HistoryLimits

    public init(root: URL, limits: HistoryLimits = .standard) throws(HistoryFolderError) {
        // Resolve system aliases in the parent only. Open the selected directory itself with O_NOFOLLOW.
        guard root.isFileURL, HistoryReadFolder.isPlainName(root.lastPathComponent),
              let resolved = realpath(root.deletingLastPathComponent().path, nil) else { throw .notAFolder }
        let parent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        let selected = parent.appendingPathComponent(root.lastPathComponent, isDirectory: true)
        self.root = selected
        let path = selected.path
        self.limits = limits
        let folder: HistoryReadFolder
        do {
            folder = try HistoryReadFolder.open(resolvedPath: path)
        } catch HistoryFileFailure.unreadable {
            throw .unreadable
        } catch {
            throw .notAFolder
        }
        let lifelogs = folder.kind(of: "lifelogs"), audio = folder.kind(of: "audio")
        guard lifelogs == .folder || audio == .folder else { throw .notAnExport }
    }

    /// Every day the export has lifelogs or audio for, oldest first, and the names it ignored.
    public func dayNames() throws(HistoryFolderError) -> (days: [String], problems: [HistoryProblem]) {
        let folder = try openRoot()
        var days = Set<String>()
        var problems: [HistoryProblem] = []
        for top in ["lifelogs", "audio"] {
            let child: HistoryReadFolder?
            do {
                child = try folder.folder(top)
            } catch HistoryFileFailure.link {
                problems.append(HistoryProblem(.linkNotFollowed))
                continue
            } catch {
                throw .unreadable
            }
            guard let child else { continue }
            let names: [String]
            do { names = try child.names() } catch { throw .unreadable }
            var ignored = 0, links = 0
            for name in names {
                guard HistoryTime.isDayName(name) else {
                    ignored += 1
                    continue
                }
                switch child.kind(of: name) {
                case .folder: days.insert(name)
                case .link: links += 1
                default: ignored += 1
                }
            }
            if ignored > 0 { problems.append(HistoryProblem(.ignoredName, count: ignored)) }
            if links > 0 { problems.append(HistoryProblem(.linkNotFollowed, count: links)) }
            guard days.count <= limits.maximumDays else { throw .tooManyDays }
        }
        return (days.sorted(), problems)
    }

    /// Reads one day's lifelogs and audio records. Never throws: what can't be used is in `problems`.
    public func readDay(_ day: String) -> HistoryDayBatch {
        var batch = HistoryDayBatch(day: day, state: .absent, timeZone: nil, entries: [], windows: [], emptyWindows: 0, problems: [])
        guard HistoryTime.isDayName(day), let folder = try? openRoot() else {
            batch.state = .rejected
            batch.problems.append(HistoryProblem(.unreadableFolder, day: day))
            return batch
        }
        readLifelogs(day, in: folder, into: &batch)
        readAudio(day, in: folder, into: &batch)
        return batch
    }

    /// Opens a saved audio file for copying, without following links and capped at the audio limit.
    func openAudio(day: String, fileName: String) throws(HistoryFileFailure) -> HistoryReadFile? {
        guard HistoryTime.isDayName(day), Self.isAudioName(fileName) else { throw .unreadable }
        let folder = try HistoryReadFolder.open(resolvedPath: root.path)
        guard let audio = try folder.folder("audio"), let dayFolder = try audio.folder(day) else { return nil }
        return try dayFolder.open(fileName, limit: limits.maximumAudioBytes)
    }

    private func openRoot() throws(HistoryFolderError) -> HistoryReadFolder {
        do {
            return try HistoryReadFolder.open(resolvedPath: root.path)
        } catch {
            throw .unreadable
        }
    }

    // MARK: Lifelogs

    private func readLifelogs(_ day: String, in root: HistoryReadFolder, into batch: inout HistoryDayBatch) {
        func reject(_ kind: HistoryProblem.Kind) {
            batch.state = .rejected
            batch.entries = []
            batch.timeZone = nil
            batch.problems.append(HistoryProblem(kind, day: day))
        }
        let folder: HistoryReadFolder
        do {
            guard let lifelogs = try root.folder("lifelogs"), let found = try lifelogs.folder(day) else { return }
            folder = found
        } catch HistoryFileFailure.link {
            return reject(.linkNotFollowed)
        } catch {
            return reject(.unreadableFolder)
        }
        let names: [String]
        do { names = try folder.names() } catch { return reject(.unreadableFolder) }

        var pages: [Int: String] = [:]
        var hasManifest = false
        var ignored = 0
        for name in names {
            if name == "_complete.json" {
                hasManifest = true
            } else if let number = Self.pageNumber(name) {
                pages[number] = name
            } else {
                ignored += 1
            }
        }
        if ignored > 0 { batch.problems.append(HistoryProblem(.ignoredName, day: day, count: ignored)) }
        guard pages.count <= limits.maximumPagesPerDay else { return reject(.tooManyPages) }

        // Which pages to read, in order, and the digest each must have.
        var order: [(name: String, digest: String?)] = []
        var expectedCount: Int?
        if hasManifest {
            let manifest: HistoryDayManifest
            do {
                guard let data = try folder.read("_complete.json", limit: limits.maximumMarkerBytes),
                      HistoryJSON.depth(of: data, atMost: 8) else { return reject(.manifestUnreadable) }
                manifest = try JSONDecoder().decode(HistoryDayManifest.self, from: data)
            } catch HistoryFileFailure.link {
                return reject(.linkNotFollowed)
            } catch {
                return reject(.manifestUnreadable)
            }
            guard manifest.day == day, manifest.lifelogs >= 0, !manifest.pages.isEmpty,
                  manifest.pages.count <= limits.maximumPagesPerDay else { return reject(.manifestDisagrees) }
            for (index, page) in manifest.pages.enumerated() {
                // The exporter numbers pages from 0001 in request order, and lists them in that order.
                guard page.file == Self.pageName(index + 1), HistoryDigest.isHex(page.sha256) else {
                    return reject(.manifestDisagrees)
                }
                guard pages[index + 1] != nil else { return reject(.pageMissing) }
                order.append((page.file, page.sha256))
            }
            guard pages.count == manifest.pages.count else { return reject(.pageUnexpected) }
            expectedCount = manifest.lifelogs
            batch.timeZone = manifest.timezone.flatMap { Self.isTimeZoneName($0) ? $0 : nil }
        } else {
            guard !pages.isEmpty else { return }
            // Without a manifest the pages must run 0001, 0002, … with no gap.
            for number in 1...pages.count {
                guard let name = pages[number] else { return reject(.pageMissing) }
                order.append((name, nil))
            }
        }

        var total = 0
        var seen: [String: Int] = [:]
        var entries: [HistoryEntry] = []
        var unusable = 0, lifelogCount = 0
        var truncatedIDs = Set<String>()
        var lastCursor: String?
        for (position, page) in order.enumerated() {
            let data: Data
            do {
                guard let read = try folder.read(page.name, limit: limits.maximumPageBytes) else { return reject(.pageMissing) }
                data = read
            } catch HistoryFileFailure.link {
                return reject(.linkNotFollowed)
            } catch HistoryFileFailure.tooLarge {
                return reject(.pageTooLarge)
            } catch {
                return reject(.pageUnreadable)
            }
            total += data.count
            guard total <= limits.maximumDayBytes else { return reject(.dayTooLarge) }
            // The digest of the bytes actually read, so a file changed after it was listed is caught too.
            if let digest = page.digest, HistoryDigest.hex(data) != digest { return reject(.pageHashMismatch) }
            let parsed: HistoryLifelogPage
            do {
                parsed = try HistoryLifelogPage.parse(data, maximumDepth: limits.maximumJSONDepth)
            } catch {
                return reject(.pageUnreadable)
            }
            // Every page but the last names a next page; the last names none (complete days), or the
            // exporter stopped partway (a day without a manifest).
            let isLast = position == order.count - 1
            if !isLast && parsed.nextCursor == nil { return reject(.pageChainBroken) }
            lastCursor = parsed.nextCursor
            lifelogCount += parsed.lifelogs.count
            guard lifelogCount <= limits.maximumEntriesPerFolder else { return reject(.dayTooLarge) }
            for raw in parsed.lifelogs {
                guard let raw else {
                    unusable += 1
                    continue
                }
                switch HistoryEntryBuilder.build(raw, day: day, timeZone: batch.timeZone, complete: hasManifest, limits: limits) {
                case .unusable:
                    unusable += 1
                case .entry(let entry, let truncated):
                    // A newer copy replaces the first in place, preserving page order.
                    if let index = seen[entry.id] {
                        let prior = entries[index]
                        guard entry.supersedes(complete: prior.complete, updated: prior.updated, sourceDay: prior.sourceDay) else { continue }
                        entries[index] = entry
                    } else {
                        seen[entry.id] = entries.count
                        entries.append(entry)
                    }
                    if truncated { truncatedIDs.insert(entry.id) } else { truncatedIDs.remove(entry.id) }
                }
            }
        }
        if let expectedCount, expectedCount != lifelogCount { return reject(.countMismatch) }
        if hasManifest {
            guard lastCursor == nil else { return reject(.pageChainBroken) }
            batch.state = .complete
        } else if lastCursor != nil {
            batch.state = .truncated
            batch.problems.append(HistoryProblem(.dayTruncated, day: day))
        } else {
            batch.state = .incomplete
            batch.problems.append(HistoryProblem(.dayIncomplete, day: day))
        }
        batch.entries = entries
        if unusable > 0 { batch.problems.append(HistoryProblem(.lifelogUnusable, day: day, count: unusable)) }
        if !truncatedIDs.isEmpty { batch.problems.append(HistoryProblem(.lifelogTruncated, day: day, count: truncatedIDs.count)) }
    }

    // MARK: Audio

    private func readAudio(_ day: String, in root: HistoryReadFolder, into batch: inout HistoryDayBatch) {
        let folder: HistoryReadFolder
        do {
            guard let audio = try root.folder("audio"), let found = try audio.folder(day) else { return }
            folder = found
        } catch HistoryFileFailure.link {
            batch.problems.append(HistoryProblem(.linkNotFollowed, day: day))
            return
        } catch {
            batch.problems.append(HistoryProblem(.windowsUnreadable, day: day))
            return
        }
        guard let names = try? folder.names() else {
            batch.problems.append(HistoryProblem(.windowsUnreadable, day: day))
            return
        }
        let audioFiles = Set(names.filter(Self.isAudioName))
        var records: [HistoryWindowRecord] = []
        var unreadableLines = 0, invalid = 0
        if names.contains("_windows.jsonl") {
            do {
                if let data = try folder.read("_windows.jsonl", limit: limits.maximumWindowsFileBytes) {
                    for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
                        guard line.count <= limits.maximumWindowLineBytes, HistoryJSON.depth(of: Data(line), atMost: 4),
                              let record = try? JSONDecoder().decode(HistoryWindowRecord.self, from: Data(line)) else {
                            // A torn last line from an interrupted run, or a damaged one: that window is skipped.
                            unreadableLines += 1
                            continue
                        }
                        records.append(record)
                    }
                }
            } catch HistoryFileFailure.link {
                batch.problems.append(HistoryProblem(.linkNotFollowed, day: day))
            } catch {
                batch.problems.append(HistoryProblem(.windowsUnreadable, day: day))
            }
        }
        // Group saved records by window, newest record first; count empty windows once each.
        var windows: [String: HistoryAudioWindow] = [:]
        var order: [String] = []
        var empty = Set<String>()
        var referenced = Set<String>()
        for record in records {
            let key = "\(record.startMilliseconds)-\(record.endMilliseconds)"
            guard record.startMilliseconds >= 0, record.endMilliseconds > record.startMilliseconds,
                  record.endMilliseconds - record.startMilliseconds <= limits.maximumWindowMilliseconds else {
                invalid += 1
                continue
            }
            switch record.status {
            case "empty":
                empty.insert(key)
            case "saved":
                guard let file = record.file, Self.isAudioName(file), let bytes = record.bytes, bytes > 0,
                      bytes <= limits.maximumAudioBytes, let digest = record.sha256, HistoryDigest.isHex(digest) else {
                    invalid += 1
                    continue
                }
                referenced.insert(file)
                if windows[key] == nil {
                    windows[key] = HistoryAudioWindow(startMilliseconds: record.startMilliseconds,
                                                      endMilliseconds: record.endMilliseconds, candidates: [])
                    order.append(key)
                }
                windows[key]!.candidates.insert(HistoryAudioWindow.Candidate(fileName: file, bytes: bytes, digest: digest), at: 0)
            default:
                invalid += 1
            }
        }
        batch.windows = order.compactMap { windows[$0] }.sorted { $0.startMilliseconds < $1.startMilliseconds }
        batch.emptyWindows = empty.subtracting(windows.keys).count
        if unreadableLines > 0 { batch.problems.append(HistoryProblem(.windowLineUnreadable, day: day, count: unreadableLines)) }
        if invalid > 0 { batch.problems.append(HistoryProblem(.windowRecordInvalid, day: day, count: invalid)) }
        let unrecorded = audioFiles.subtracting(referenced).count
        if unrecorded > 0 { batch.problems.append(HistoryProblem(.audioUnrecorded, day: day, count: unrecorded)) }
    }

    // MARK: Names

    static func pageName(_ number: Int) -> String {
        let digits = String(number)
        return "page-" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits + ".json"
    }

    /// The page number of `page-NNNN.json` (four or more digits, written as the exporter writes it).
    static func pageNumber(_ name: String) -> Int? {
        guard name.hasPrefix("page-"), name.hasSuffix(".json") else { return nil }
        let digits = name.dropFirst(5).dropLast(5)
        guard digits.count >= 4, digits.count <= 6, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(digits), number >= 1, pageName(number) == name else { return nil }
        return number
    }

    /// `HHMM-HHMM.ogg` or `HHMM-HHMM.recheck-<digits>.ogg`, as the exporter names audio.
    static func isAudioName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        func digits(_ range: Range<Int>) -> Bool { range.allSatisfy { bytes.indices.contains($0) && (48...57).contains(bytes[$0]) } }
        guard bytes.count >= 13, digits(0..<4), bytes[4] == 45, digits(5..<9), name.hasSuffix(".ogg") else { return false }
        let middle = bytes[9..<(bytes.count - 4)]
        if middle.isEmpty { return true }
        let prefix = Array(".recheck-".utf8)
        guard middle.count > prefix.count, middle.count <= prefix.count + 20, Array(middle.prefix(prefix.count)) == prefix else {
            return false
        }
        return middle.dropFirst(prefix.count).allSatisfy { (48...57).contains($0) }
    }

    /// The shape of a time zone identifier: 1 to 64 ASCII letters, digits and `/ _ + -`.
    static func isTimeZoneName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 64
            && name.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [47, 95, 43, 45].contains($0) }
    }
}
