import CryptoKit
import Foundation
import PendantCore

struct Fingerprint: Codable, Equatable {
    let session: UInt32
    let index: UInt32
    let bufferSHA256: String
    let flashSHA256: String
    let classification: String
}

struct TrialReport: Encodable {
    let trial = UUID()
    let started = Date()
    var finished: Date?
    var resumedFrom: UUID?
    var peripheral: String?
    var result = "Preparing"
    var snapshots: [TrialStorageSnapshot] = []
    var commands: [String] = []
    var expected: [UInt32] = []
    var discardedBaseline: [[UInt32]] = [[], []]
    var pageErrors: [[TrialPageError]] = [[], []]
    var first: [Fingerprint] = []
    var second: [Fingerprint] = []
    var flashHashesMatch: Bool?
    var bufferHashesMatch: Bool?
}

struct TrialPageError: Codable {
    let index: UInt32?
    let reason: String
}

struct PreviousWindow: Decodable {
    let trial: UUID
    let resumedFrom: UUID?
    let peripheral: UUID
    let snapshots: [TrialStorageSnapshot]
    let expected: [UInt32]

    init(id: UUID, data: Data) throws {
        self = try JSONDecoder().decode(Self.self, from: data)
        guard trial == id, resumedFrom == nil, snapshots.count >= 2,
              let lower = expected.first, let upper = expected.last, expected.count <= 256,
              upper >= lower, Int64(upper) - Int64(lower) + 1 == Int64(expected.count),
              expected == Array(lower...upper) else { throw CoreError.invalidScope }
        let baseline = snapshots[0], recorded = snapshots[1]
        guard (-1...Int64(Int32.max)).contains(baseline.newest), upper <= UInt32(Int32.max),
              baseline.totalPages == recorded.totalPages, recorded.newest == Int64(upper),
              baseline.oldest == recorded.oldest,
              (baseline.isEmpty ? Int64(recorded.oldest) : baseline.newest + 1) == Int64(lower),
              Int64(lower) - Int64(recorded.oldest) >= 0, Int64(lower) - Int64(recorded.oldest) <= 32 else {
            throw CoreError.invalidScope
        }
    }

    static func recorder(in data: Data, for id: UUID) -> UUID? {
        struct Identity: Decodable { let trial: UUID; let peripheral: UUID }
        guard let identity = try? JSONDecoder().decode(Identity.self, from: data), identity.trial == id else { return nil }
        return identity.peripheral
    }
}

// Each connection writes its own archive. Reopen and hash the stored bytes before comparing.
final class TrialFiles {
    let folder: URL
    private var archive: Archive?
    private var passFolder: URL?
    private var device = ""
    private var day = ""
    private var seen: [UInt32: Fingerprint] = [:]
    private var originalHashes: [UInt32: String] = [:]

    init(id: UUID, documents: URL = .documentsDirectory) throws {
        let root = Self.evidenceDirectory(in: documents)
        try Self.prepareDirectory(root)
        folder = root.appending(path: "Trial-" + id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        try DurableReplacement.syncDirectory(root)
    }

    // The pointer refers to the original window even when a retry uses a fresh archive.
    struct Recovery: Codable, Equatable {
        let window: UUID
        var cleanupPending: Bool
        var abandoned: Bool
        var peripheral: UUID?

        init(window: UUID, cleanupPending: Bool, abandoned: Bool = false, peripheral: UUID? = nil) {
            self.window = window
            self.cleanupPending = cleanupPending
            self.abandoned = abandoned
            self.peripheral = peripheral
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            window = try fields.decode(UUID.self, forKey: .window)
            cleanupPending = try fields.decode(Bool.self, forKey: .cleanupPending)
            abandoned = try fields.decodeIfPresent(Bool.self, forKey: .abandoned) ?? false
            peripheral = try fields.decodeIfPresent(UUID.self, forKey: .peripheral)
        }
    }

    enum RecoveryAction: String, Codable {
        case recoveredRecorder, correlatedStopStatus, correlatedFreshStatus, operatorObservedIdle, abandoned
    }

    struct RecoveryEvent: Codable {
        let action: RecoveryAction
        let window: UUID
        let peripheral: UUID?
        var requestID: UInt32? = nil
        var date = Date()
    }

    struct OwnerReview: Codable, Equatable {
        let id: UUID
        let paths: [String]
        var filename: String { "owner-review-\(id.uuidString).json" }
    }

    struct RecoveryJournal: Codable {
        var active: Recovery?
        var abandoned: [Recovery] = []
        var events: [RecoveryEvent] = []
        // The legacy files stay in place. Only the exact bytes already handled may be ignored.
        var handledLegacy: [String: Data]?
        var ownerReview: OwnerReview?

        func hasAbandoned(_ id: UUID) -> Bool {
            abandoned.contains { $0.window == id }
        }
    }

    struct RecoveryStore {
        enum Step: CaseIterable {
            case recordWritten, recordSynced, recordRenamed, recordDirectorySynced
        }

        let documents: URL
        let applicationSupport: URL
        var read: (URL) throws -> Data = { try Data(contentsOf: $0) }
        var checkpoint: (Step) throws -> Void = { _ in }

        var directory: URL { applicationSupport.appending(path: "Pendant Trial Recovery", directoryHint: .isDirectory) }
        var marker: URL { directory.appending(path: "recovery-state.json") }
        var export: URL { TrialFiles.evidenceDirectory(in: documents).appending(path: marker.lastPathComponent) }
        func load() throws -> RecoveryJournal {
            let bytes = try TrialFiles.contains(marker) ? read(marker) : nil
            let decoded = bytes.flatMap { try? JSONDecoder().decode(RecoveryJournal.self, from: $0) }
            var journal = decoded ?? RecoveryJournal()
            let legacy = try legacyCopies()
            let validActive = journal.active.map {
                $0.abandoned == journal.hasAbandoned($0.window) && (!$0.abandoned || $0.cleanupPending)
            } ?? true
            let validJournal = bytes == nil || (decoded != nil && validActive)
            if !validJournal || legacy.contains(where: { journal.handledLegacy?[$0.key] != $0.value }) {
                let records = legacy.values.compactMap { try? decodeLegacy($0) }
                if validJournal, journal.handledLegacy == nil, let first = records.first,
                   records.count == legacy.count, records.allSatisfy({ $0 == first }),
                   bytes == nil || journal.active == first, !first.abandoned || first.cleanupPending,
                   first.abandoned || !journal.hasAbandoned(first.window) {
                    journal.active = first
                    if first.abandoned && !journal.hasAbandoned(first.window) { journal.abandoned.append(first) }
                } else {
                    var copies = legacy
                    copies["Library/Application Support/Pendant Trial Recovery/recovery-state.json"] = bytes
                    let review = OwnerReview(id: UUID(), paths: copies.keys.sorted())
                    try TrialFiles.prepareDirectory(directory)
                    // Preserve each source byte-for-byte before replacing the private journal.
                    try DurableReplacement.write(JSONEncoder().encode(copies), to: directory.appending(path: review.filename),
                                                 protection: .completeFileProtection)
                    journal.active = nil
                    journal.ownerReview = review
                }
                journal.handledLegacy = (journal.handledLegacy ?? [:]).merging(legacy) { _, current in current }
                try commit(journal)
            } else if let bytes {
                try DurableReplacement.syncDirectory(directory)
                exportCopy(bytes, to: export)
            }
            if let review = journal.ownerReview, let snapshot = try? Data(contentsOf: directory.appending(path: review.filename)) {
                exportCopy(snapshot, to: export.deletingLastPathComponent().appending(path: review.filename))
            }
            return journal
        }

        private func legacyCopies() throws -> [String: Data] {
            var copies: [String: Data] = [:]
            for (root, name) in [(documents, "Documents"), (TrialFiles.evidenceDirectory(in: documents), "Documents/Trial Evidence")] {
                let legacy = root.appending(path: ".active-batch")
                if try TrialFiles.contains(legacy) { copies[name + "/.active-batch"] = try read(legacy) }
            }
            return copies
        }

        func abandon(_ review: OwnerReview) throws {
            var journal = try load()
            guard journal.ownerReview == review else { throw CoreError.conflict }
            _ = try read(directory.appending(path: review.filename))
            // Conflicting records cannot establish idle, even when one says cleanup is complete.
            let cleanup = Recovery(window: review.id, cleanupPending: true, abandoned: true)
            journal.active = cleanup
            journal.abandoned.append(cleanup)
            journal.events.append(.init(action: .abandoned, window: cleanup.window, peripheral: nil))
            journal.ownerReview = nil
            try commit(journal)
        }

        func save(_ next: Recovery?, replacing previous: Recovery?, event: RecoveryEvent? = nil) throws {
            var journal = try load()
            guard journal.ownerReview == nil, journal.active == previous else { throw CoreError.conflict }
            if let previous, previous.cleanupPending, next?.cleanupPending != true {
                guard let event, event.action == .correlatedFreshStatus || event.action == .correlatedStopStatus,
                      let request = event.requestID, request != 0, let recorder = event.peripheral,
                      previous.peripheral == nil || previous.peripheral == recorder else { throw CoreError.conflict }
            }
            if let event {
                guard let previous, event.window == previous.window else { throw CoreError.conflict }
                if event.action == .abandoned {
                    var retired = previous
                    retired.abandoned = true
                    retired.peripheral = event.peripheral ?? retired.peripheral
                    journal.abandoned.append(retired)
                }
                journal.events.append(event)
            }
            if let next {
                guard next.abandoned == journal.hasAbandoned(next.window),
                      !next.abandoned || next.cleanupPending else { throw CoreError.conflict }
            }
            journal.active = next
            try commit(journal)
        }

        private func decodeLegacy(_ data: Data) throws -> Recovery {
            if let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) {
                return Recovery(window: id, cleanupPending: true)
            }
            return try JSONDecoder().decode(Recovery.self, from: data)
        }

        private func commit(_ journal: RecoveryJournal) throws {
            try TrialFiles.prepareDirectory(applicationSupport, excludeFromBackup: false)
            try TrialFiles.prepareDirectory(directory)
            let bytes = try JSONEncoder().encode(journal)
            try DurableReplacement.write(bytes, to: marker, protection: .completeFileProtection) { stage in
                switch stage {
                case .written: try checkpoint(.recordWritten)
                case .fileSynced: try checkpoint(.recordSynced)
                case .renamed: try checkpoint(.recordRenamed)
                case .directorySynced: try checkpoint(.recordDirectorySynced)
                }
            }
            exportCopy(bytes, to: export)
        }

        private func exportCopy(_ bytes: Data, to export: URL) {
            // The shared copy can be removed by the owner. It is never read as recovery state.
            guard (try? Data(contentsOf: export)) != bytes else { return }
            do {
                try TrialFiles.prepareDirectory(export.deletingLastPathComponent())
                try DurableReplacement.write(bytes, to: export, protection: .completeFileProtection)
            } catch {
                // Relaunch or the next transition retries the export from the private journal.
            }
        }
    }

    static func evidenceDirectory(in documents: URL) -> URL {
        documents.appending(path: "Trial Evidence", directoryHint: .isDirectory)
    }

    private static func prepareDirectory(_ path: URL, excludeFromBackup: Bool = true) throws {
        var path = path
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        if excludeFromBackup {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try path.setResourceValues(values)
        }
        try DurableReplacement.syncDirectory(path.deletingLastPathComponent())
    }

    static func reportURL(for id: UUID, in documents: URL) throws -> URL {
        let name = "Trial-" + id.uuidString
        let current = evidenceDirectory(in: documents).appending(path: name)
        let legacy = documents.appending(path: name)
        let hasCurrent = try contains(current)
        guard try !hasCurrent || !contains(legacy) else { throw CoreError.conflict }
        return (hasCurrent ? current : legacy).appending(path: "report.json")
    }

    private static func contains(_ file: URL) throws -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).contains(file.lastPathComponent)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return false
        }
    }

    static func missing(_ file: URL, after error: Error) throws -> Bool {
        let failure = error as NSError
        guard failure.domain == NSCocoaErrorDomain,
              [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) else { return false }
        return try !contains(file.deletingLastPathComponent()) || !contains(file)
    }

    func save(_ report: TrialReport) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try DurableReplacement.write(encoder.encode(report), to: folder.appending(path: "report.json"),
                                     protection: .completeFileProtection)
    }

    func start(pass: Int, device: UUID) throws {
        let root = folder.appending(path: "pass-\(pass)")
        guard !FileManager.default.fileExists(atPath: root.path), archive == nil else { throw CoreError.conflict }
        self.device = device.uuidString
        day = String(ISO8601DateFormatter().string(from: Date()).prefix(10))
        passFolder = root
        seen = [:]
        originalHashes = [:]
        archive = try Archive(root: root, backupRoot: nil, protection: .completeUnlessOpen)
    }

    private static func hash(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fingerprint(_ page: FlashPage) throws -> Fingerprint {
        guard page.classification != .malformed, let index = page.index, let session = page.session,
              let flash = page.flashPageBytes else {
            throw CoreError.malformed
        }
        return Fingerprint(session: session, index: index, bufferSHA256: hash(page.raw),
                           flashSHA256: hash(flash), classification: page.classification.rawValue)
    }

    enum Capture: Equatable { case discarded(UInt32), stored(complete: Bool) }

    func capture(_ bytes: Data, expected: Set<UInt32>, excluded: Set<UInt32> = []) throws -> Capture {
        let index: UInt32
        do { index = try FlashPage.trialIndex(of: bytes) }
        catch {
            if let candidate = FlashPage.trialIndexCandidates(of: bytes).first(where: expected.contains) {
                guard let archive else { throw CoreError.invalidScope }
                try archive.preserveUnverifiedCapture(bytes, index: candidate, conflictingReplay: false)
            }
            throw error
        }
        guard !expected.contains(index) || !excluded.contains(index) else { throw CoreError.conflict }
        if excluded.contains(index) { return .discarded(index) }
        guard expected.contains(index) else { throw CoreError.invalidScope }
        guard let archive else { throw CoreError.invalidScope }
        let hash = Self.hash(bytes)
        if let original = originalHashes[index] {
            if original != hash {
                try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: true)
                throw CoreError.conflict
            }
            guard seen[index] != nil else { throw CoreError.malformed }
            return .stored(complete: Set(seen.keys) == expected)
        }
        let session: UInt32
        do { session = try FlashPage.trialSession(of: bytes) }
        catch {
            try archive.preserveUnverifiedCapture(bytes, index: index, conflictingReplay: false)
            originalHashes[index] = hash
            throw error
        }
        let scope = try PageScope(device: device, session: session, epoch: "trial")
        let page = try archive.capture(storageBuffer: bytes, scope: scope, index: index, day: day)
        originalHashes[index] = hash
        let trialPage = page.index == nil && index == 0 ? FlashPage.trialPage(storageBuffer: bytes) : page
        seen[index] = try Self.fingerprint(trialPage)
        return .stored(complete: Set(seen.keys) == expected)
    }

    func finish(allowIncomplete: Bool = false) throws -> [Fingerprint] {
        guard let passFolder else { return [] }
        archive?.close()
        archive = nil
        self.passFolder = nil
        let disk = try Archive(root: passFolder, backupRoot: nil, protection: .completeUnlessOpen)
        defer { disk.close() }
        var saved: [Fingerprint] = []
        try disk.forEachEntry { entry in
            let raw = try Data(contentsOf: passFolder.appending(path: entry.rawPath))
            guard entry.sha256 == Self.hash(raw), originalHashes[entry.index] == entry.sha256 else { throw CoreError.conflict }
            if allowIncomplete && seen[entry.index] == nil { return }
            let mark = try Self.fingerprint(FlashPage.trialPage(storageBuffer: raw))
            guard seen[mark.index] == mark else { throw CoreError.conflict }
            saved.append(mark)
        }
        guard saved.count == seen.count, allowIncomplete || originalHashes.count == seen.count else { throw CoreError.conflict }
        return saved.sorted { $0.index < $1.index }
    }

    static func compare(first: [Fingerprint], second: [Fingerprint], expected: [UInt32]) throws -> (flash: Bool, buffer: Bool) {
        guard !expected.isEmpty, expected == Array(Set(expected)).sorted(),
              first.map(\.index) == expected, second.map(\.index) == expected else { throw CoreError.conflict }
        let pairs = zip(first, second)
        return (pairs.allSatisfy { $0.session == $1.session && $0.flashSHA256 == $1.flashSHA256 },
                pairs.allSatisfy { $0.session == $1.session && $0.bufferSHA256 == $1.bufferSHA256 })
    }
}
