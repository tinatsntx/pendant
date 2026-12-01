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
    let finished: Date?
    let commands: [String]
    let peripheral: UUID
    let snapshots: [TrialStorageSnapshot]
    let expected: [UInt32]
    let flashHashesMatch: Bool?

    var interrupted: Bool { finished == nil }

    init(id: UUID, documents: URL = .documentsDirectory, fromRecovery: Bool = false,
         read: (URL) throws -> Data = { try Data(contentsOf: $0) }) throws {
        try self.init(id: id, data: read(TrialFiles.reportURL(for: id, in: documents)), fromRecovery: fromRecovery)
    }

    init(id: UUID, data: Data, fromRecovery: Bool) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self = try decoder.decode(Self.self, from: data)
        guard trial == id, snapshots.count >= 2,
              fromRecovery || flashHashesMatch == nil &&
                (finished != nil || commands.contains(where: { $0.split(separator: " ").last == "startBatch" })),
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
        var abandoned = false
        var peripheral: UUID? = nil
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

    struct RecoveryJournal: Codable {
        var active: Recovery?
        var abandoned: [Recovery] = []
        var events: [RecoveryEvent] = []

        func hasAbandoned(_ id: UUID) -> Bool {
            abandoned.contains { $0.window == id }
        }
    }

    struct RecoveryStore {
        enum Step: CaseIterable {
            case recordWritten, recordSynced, recordRenamed, recordDirectorySynced
            case legacyWindowMoved, legacyDestinationSynced, legacySourceSynced
            case legacyMarkerRemoved, legacyMarkerDirectorySynced
        }

        let documents: URL
        let applicationSupport: URL
        var read: (URL) throws -> Data = { try Data(contentsOf: $0) }
        var checkpoint: (Step) throws -> Void = { _ in }

        var directory: URL { applicationSupport.appending(path: "Pendant Trial Recovery", directoryHint: .isDirectory) }
        var marker: URL { directory.appending(path: "recovery-state.json") }
        var export: URL { TrialFiles.evidenceDirectory(in: documents).appending(path: marker.lastPathComponent) }
        private var legacyMarkers: [URL] {
            [documents, TrialFiles.evidenceDirectory(in: documents)].map { $0.appending(path: ".active-batch") }
        }

        func load() throws -> RecoveryJournal {
            if try TrialFiles.contains(directory), try TrialFiles.contains(marker) {
                let bytes = try read(marker)
                let journal = try JSONDecoder().decode(RecoveryJournal.self, from: bytes)
                if let active = journal.active {
                    guard active.abandoned == journal.hasAbandoned(active.window),
                          !active.abandoned || active.cleanupPending else { throw CoreError.invalidScope }
                }
                try DurableReplacement.syncDirectory(directory)
                try? retireLegacyMarkers()
                exportCopy(bytes)
                return journal
            }
            return try migrate()
        }

        func save(_ next: Recovery?, replacing previous: Recovery?, event: RecoveryEvent? = nil) throws {
            var journal = try load()
            guard journal.active == previous else { throw CoreError.conflict }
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

        private func migrate() throws -> RecoveryJournal {
            let sources = try legacyMarkers.filter { try TrialFiles.contains($0.deletingLastPathComponent()) && TrialFiles.contains($0) }
            let records = try sources.map { try decodeLegacy(read($0)) }
            guard records.allSatisfy({ $0 == records.first }) else { throw CoreError.conflict }
            var journal = RecoveryJournal(active: records.first)
            for root in legacyMarkers.map({ $0.deletingLastPathComponent() }) where try TrialFiles.contains(root) {
                let evidence = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                for file in evidence where file.lastPathComponent.hasPrefix("abandoned-marker-") {
                    var retired = try decodeLegacy(read(file))
                    retired.abandoned = true
                    if !journal.hasAbandoned(retired.window) { journal.abandoned.append(retired) }
                }
            }
            if let active = journal.active {
                guard active.abandoned || !journal.hasAbandoned(active.window),
                      !active.abandoned || active.cleanupPending else { throw CoreError.conflict }
                if active.abandoned && !journal.hasAbandoned(active.window) { journal.abandoned.append(active) }
                // Leave the legacy marker in place until both the evidence move and private commit are durable.
                try migrateWindow(active.window)
            }
            if !sources.isEmpty || !journal.abandoned.isEmpty {
                try commit(journal)
                try retireLegacyMarkers()
            }
            return journal
        }

        private func decodeLegacy(_ data: Data) throws -> Recovery {
            if let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) {
                return Recovery(window: id, cleanupPending: true)
            }
            return try JSONDecoder().decode(Recovery.self, from: data)
        }

        private func migrateWindow(_ id: UUID) throws {
            let legacy = documents.appending(path: "Trial-" + id.uuidString)
            let root = TrialFiles.evidenceDirectory(in: documents)
            if try TrialFiles.contains(legacy) {
                try TrialFiles.prepareDirectory(root)
                let destination = root.appending(path: legacy.lastPathComponent)
                guard try !TrialFiles.contains(destination) else { throw CoreError.conflict }
                try FileManager.default.moveItem(at: legacy, to: destination)
                try checkpoint(.legacyWindowMoved)
            }
            if try TrialFiles.contains(root) {
                try DurableReplacement.syncDirectory(root)
                try checkpoint(.legacyDestinationSynced)
            }
            try DurableReplacement.syncDirectory(documents)
            try checkpoint(.legacySourceSynced)
        }

        private func retireLegacyMarkers() throws {
            for legacy in legacyMarkers {
                let root = legacy.deletingLastPathComponent()
                guard try TrialFiles.contains(root), try TrialFiles.contains(legacy) else { continue }
                try FileManager.default.removeItem(at: legacy)
                try checkpoint(.legacyMarkerRemoved)
                try DurableReplacement.syncDirectory(root)
                try checkpoint(.legacyMarkerDirectorySynced)
            }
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
            exportCopy(bytes)
        }

        private func exportCopy(_ bytes: Data) {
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
        let root = evidenceDirectory(in: documents)
        let parent = try contains(root) && contains(root.appending(path: name)) ? root : documents
        return parent.appending(path: name).appending(path: "report.json")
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
        seen[index] = try Self.fingerprint(page)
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
            let mark = try Self.fingerprint(FlashPage(storageBuffer: raw))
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
