import Foundation

/// Implementations coordinate both immutable documents against edits or replacement through
/// the entire snapshot callback. The upload query must describe the exact versions being read.
public protocol ArchiveCloudStore: Sendable {
    var available: Bool { get }
    func stage(_ bytes: Data, manifest: Data, for entry: LedgerEntry) throws
    func withSnapshot(for entry: LedgerEntry,
                      _ body: (Data, Data, () throws -> Bool) throws -> Void) throws
    /// Start a download if needed. Return nil until the current version is readable.
    func contentsOrRequestDownload(for entry: LedgerEntry) throws -> Data?
    func evictCachedPage(for entry: LedgerEntry) throws
}

public enum ArchiveOffloadError: LocalizedError, Equatable {
    case unavailable, downloading, changedCopy, inaccessible
    case phoneCopyRequired(UInt32)
    public var errorDescription: String? {
        switch self {
        case .unavailable: "Choose an iCloud Drive folder in Archive › Recording storage to offload or download cloud recordings."
        case .phoneCopyRequired(let index): "Page \(index) is in iCloud Drive. A verified copy on this iPhone is required for Pendant storage freeing."
        case .downloading: "Downloading from iCloud"
        case .changedCopy: "The iCloud Drive copy failed verification."
        case .inaccessible: "The iCloud Drive document could not be read. Check iCloud Drive and retry."
        }
    }
}

/// Rebuild the recording list and transcript links even if the derived audio index was purged.
public struct OffloadedPage: Codable, Equatable, Sendable {
    public let entry: LedgerEntry
    public let byteCount: Int
    public let classification: PageClassification
    let strictClassification: PageClassification
    let decodeVerified: Bool
    public let timestampMilliseconds: UInt64?
    public let packetCount: Int
    public let packetTOCs: [UInt8]
}

public enum OffloadDisposition: Equatable { case kept, awaitingUpload, offloaded }
enum OffloadStep: CaseIterable { case copied, verified, uploaded, indexed, removed }

extension Archive {
    public func setOffloadStore(_ store: (any ArchiveCloudStore)?) {
        lock.withLock { offloadStore = store }
    }

    private func receiptURL(_ entry: LedgerEntry) -> URL {
        root.appendingPathComponent("offload-index/" + entry.rawPath + ".json")
    }

    func uploadedReceipt(_ entry: LedgerEntry) throws -> OffloadedPage? {
        let url = receiptURL(entry)
        try LocalFiles.checkPath(url)
        guard try LocalFiles.exists(url) else { return nil }
        let record = try JSONDecoder().decode(OffloadedPage.self, from: local.read(url))
        guard record.entry == entry, entry.verified, (1...4_194_304).contains(record.byteCount),
              (0...record.byteCount).contains(record.packetCount) else { throw CoreError.corruptLedger }
        return record
    }

    public func offloadedPage(_ entry: LedgerEntry) throws -> OffloadedPage? {
        try lock.withLock {
            let raw = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
            guard try !LocalFiles.exists(raw) else { return nil }
            return try uploadedReceipt(entry)
        }
    }

    /// Includes the brief overlap after the uploaded receipt is synced and before primary cleanup.
    public func uploadedCopy(_ entry: LedgerEntry) throws -> OffloadedPage? {
        try lock.withLock {
            _ = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
            return try uploadedReceipt(entry)
        }
    }

    func resolveCloudPage(_ entry: LedgerEntry) throws -> Data {
        guard let store = offloadStore, store.available else { throw ArchiveOffloadError.unavailable }
        do {
            guard let bytes = try store.contentsOrRequestDownload(for: entry) else { throw ArchiveOffloadError.downloading }
            guard SHA256.hex(bytes) == entry.sha256 else { throw ArchiveOffloadError.changedCopy }
            return bytes
        } catch let error as ArchiveOffloadError { throw error }
        catch { throw ArchiveOffloadError.inaccessible }
    }

    /// On Keeper's serial archive queue, journalAllowsRemoval must consult the current
    /// deletion journal. An unreadable or unresolved decision must return false or throw.
    public func offload(_ entry: LedgerEntry, olderThan days: Int = 30, minimumRetentionDays: Int = 7,
                        now: Date = Date(), journalAllowsRemoval: () throws -> Bool) throws -> OffloadDisposition {
        try offload(entry, days: days, minimumRetentionDays: minimumRetentionDays, now: now,
                    journalAllowsRemoval: journalAllowsRemoval, checkpoint: { _ in })
    }

    func offload(_ entry: LedgerEntry, days: Int, minimumRetentionDays: Int = 7, now: Date,
                 journalAllowsRemoval: () throws -> Bool,
                 checkpoint: (OffloadStep) throws -> Void) throws -> OffloadDisposition {
        try lock.withLock {
            guard state == .ready, recordingTimeProgress.complete, let store = offloadStore, store.available, entry.verified,
                  try committedEntry(scope: entry.scope, index: entry.index) == entry else { return .kept }
            let raw = try rawURL(entry.rawPath, in: root, scope: entry.scope, index: entry.index)
            let eviction = receiptURL(entry).appendingPathExtension("eviction")
            guard try LocalFiles.exists(raw) else {
                if try LocalFiles.exists(eviction), try uploadedReceipt(entry) != nil {
                    try finishEviction(entry, marker: eviction, store: store)
                }
                return .kept
            }
            let day = raw.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "yyyy-MM-dd"
            let minDays = max(1, minimumRetentionDays)
            guard let cutoff = calendar.date(byAdding: .day, value: -min(365, max(minDays, days)), to: calendar.startOfDay(for: now)),
                  day < formatter.string(from: cutoff), try journalAllowsRemoval(), try !hasOffloadHold(entry) else { return .kept }
            let bytes = try verifiedPrimary(entry)
            let page = FlashPage.trialPage(storageBuffer: bytes)
            guard page.flashPageBytes != nil, page.classification != .malformed,
                  page.index == entry.index, page.session == entry.scope.session else { return .kept }
            // Older writers or imported archives can have a stale day folder. Honor the newer date.
            guard let timestamp = page.timestampMilliseconds else { return .kept }
            let recorded = Date(timeIntervalSince1970: Double(timestamp) / 1_000)
            guard RecordingTime.trusted(recorded, in: root, scope: entry.scope, index: entry.index),
                  recorded < cutoff else { return .kept }
            let strict = FlashPage(storageBuffer: bytes)
            let record = OffloadedPage(entry: entry, byteCount: bytes.count, classification: page.classification,
                                       strictClassification: strict.classification, decodeVerified: verifiedDecodeBeforeOffload(entry, page: strict),
                                       timestampMilliseconds: page.timestampMilliseconds, packetCount: page.frames.count,
                                       packetTOCs: Set(page.frames.compactMap(\.first)).sorted())
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            // Keep the first receipt stable across retries, even if a decoder implementation changes.
            let prior = try uploadedReceipt(entry)
            let manifest = try encoder.encode(prior ?? record)
            try store.stage(bytes, manifest: manifest, for: entry)
            try checkpoint(.copied)
            var disposition = OffloadDisposition.awaitingUpload
            try store.withSnapshot(for: entry) { cloudBytes, cloudManifest, uploaded in
                guard SHA256.hex(cloudBytes) == entry.sha256, cloudManifest == manifest else {
                    throw ArchiveOffloadError.changedCopy
                }
                try checkpoint(.verified)
                guard try uploaded(), store.available, try journalAllowsRemoval(), try !hasOffloadHold(entry) else { return }
                try checkpoint(.uploaded)
                // writeOnce fsyncs both receipt and parent, including on replay after an interrupted directory sync.
                let receipt = receiptURL(entry)
                try local.writeOnce(manifest, to: receipt)
                try local.writeOnce(Data(entry.sha256.utf8), to: eviction)
                // A previous process can die between mkdir and syncing its parent. Re-sync every ancestor
                // that makes this index reachable, even when writeOnce found an existing identical receipt.
                var parent = receipt.deletingLastPathComponent()
                while parent.path != root.path {
                    try LocalFiles.syncDirectory(parent)
                    parent.deleteLastPathComponent()
                }
                try LocalFiles.syncDirectory(root)
                try checkpoint(.indexed)
                guard try local.read(raw) == bytes else { throw CoreError.conflict }
                guard try journalAllowsRemoval(), store.available, try uploaded() else { return }
                try FileManager.default.removeItem(at: raw)
                try LocalFiles.syncDirectory(raw.deletingLastPathComponent())
                try checkpoint(.removed)
                disposition = .offloaded
            }
            // Eviction clears only the OS-managed download. A failed eviction leaves extra bytes on the phone.
            if disposition == .offloaded { try finishEviction(entry, marker: eviction, store: store) }
            return disposition
        }
    }

    private func finishEviction(_ entry: LedgerEntry, marker: URL, store: any ArchiveCloudStore) throws {
        guard try local.read(marker) == Data(entry.sha256.utf8) else { throw CoreError.corruptLedger }
        try store.evictCachedPage(for: entry)
        try FileManager.default.removeItem(at: marker)
        try LocalFiles.syncDirectory(marker.deletingLastPathComponent())
    }

    private func hasOffloadHold(_ entry: LedgerEntry) throws -> Bool {
        // M4 retains the pending intent after confirmation. Only an identical confirmation closes it.
        let pending = root.appendingPathComponent("ledger/ack-trial.pending.json")
        let confirmed = root.appendingPathComponent("ledger/ack-trial.confirmed.json")
        if try LocalFiles.exists(pending) {
            guard try LocalFiles.exists(confirmed) else { return true }
            let intent = try local.read(pending)
            guard try local.read(confirmed) == intent,
                  (try? JSONSerialization.jsonObject(with: intent)) is [String: Any] else { return true }
        }
        // Unattributed recovery evidence can refer to any scope. Retain all originals until resolved.
        for name in ["recovery", "quarantine", "evidence", "unverified", "conflicts", "evidence-inventory"] {
            let dir = root.appendingPathComponent(name)
            try LocalFiles.checkPath(dir)
            guard try LocalFiles.exists(dir) else { continue }
            guard try dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return true }
            var failure: Error?
            guard let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, errorHandler: { _, error in
                failure = error
                return false
            }) else { throw CoreError.storageFailure }
            for case let file as URL in walk {
                let values = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true { return true }
                if values.isDirectory == true { continue }
                // Archived `.fault` markers under `recovery/faults/` record past faults that have already
                // been recovered (`retryAfterFreeingSpace` / `retryAfterIOFault`); they are diagnostic history,
                // not unresolved recovery evidence.
                if name == "recovery",
                   file.deletingLastPathComponent().lastPathComponent == "faults",
                   file.pathExtension == "fault" {
                    continue
                }
                let leaf = file.deletingPathExtension().lastPathComponent.split(separator: "-")
                if ["recovery", "quarantine", "evidence"].contains(name) || leaf.count != 2 ||
                    UInt32(leaf[0]) == nil || UInt32(leaf[0]) == entry.index || leaf[1] == Substring(entry.sha256) { return true }
            }
            if let failure { throw failure }
        }
        return false
    }
}
