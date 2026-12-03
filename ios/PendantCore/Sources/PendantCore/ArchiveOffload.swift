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
        case .unavailable: "iCloud offload needs the Apple Developer Program build — recordings stay on this iPhone"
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
    public func offload(_ entry: LedgerEntry, olderThan days: Int = 30, now: Date = Date(),
                        journalAllowsRemoval: () throws -> Bool) throws -> OffloadDisposition {
        try offload(entry, days: days, now: now, journalAllowsRemoval: journalAllowsRemoval, checkpoint: { _ in })
    }

    func offload(_ entry: LedgerEntry, days: Int, now: Date, journalAllowsRemoval: () throws -> Bool,
                 checkpoint: (OffloadStep) throws -> Void) throws -> OffloadDisposition {
        try lock.withLock {
            guard state == .ready, let store = offloadStore, store.available, entry.verified,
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
            guard let cutoff = calendar.date(byAdding: .day, value: -min(365, max(7, days)), to: calendar.startOfDay(for: now)),
                  day < formatter.string(from: cutoff), try journalAllowsRemoval(), try !hasOffloadHold(entry) else { return .kept }
            let bytes = try verifiedPrimary(entry)
            let page = FlashPage.trialPage(storageBuffer: bytes)
            guard page.flashPageBytes != nil, page.classification != .malformed,
                  page.index == entry.index, page.session == entry.scope.session else { return .kept }
            // Older writers or imported archives can have a stale day folder. Honor the newer date.
            if let timestamp = page.timestampMilliseconds,
               Date(timeIntervalSince1970: Double(timestamp) / 1_000) >= cutoff { return .kept }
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

    /// True when recovery or review evidence keeps this page's original on the phone: an unresolved
    /// recovery, quarantine or evidence file, or a conflicting or unverified copy with the same index or
    /// hash. A repaired page always has one: the empty payload it replaced. The host reports it.
    public func evidenceKeepsOnPhone(_ entry: LedgerEntry) throws -> Bool {
        try lock.withLock { try hasOffloadHold(entry) }
    }

    // MARK: Forgotten recorders (rule R2)

    /// `offload-index` is included in device backups, unlike the storage-freeing journal, so a restored
    /// iPhone still knows which recorders the owner forgot. One marker per recorder device.
    private func forgottenMarker(_ device: String) throws -> URL {
        // The same character rules as a ledger scope keep the name a single safe path component.
        _ = try PageScope(device: device, session: 0, epoch: "forgotten")
        return root.appendingPathComponent("offload-index/forgotten/\(device).json")
    }

    /// The owner retired this recorder ("Forget this Pendant"). Its raw pages may then leave the phone
    /// although its Pendant may still hold them. The host must call `rememberRecorder` before it archives
    /// any later page of this recorder. Idempotent.
    public func forgetRecorder(_ device: String) throws {
        try lock.withLock {
            // writeOnce creates and syncs the folder, publishes by rename and syncs the folder again.
            try local.writeOnce(Data(device.utf8), to: forgottenMarker(device))
        }
    }

    /// Undo `forgetRecorder`. Durable before it returns: the unlink and its directory are synced.
    public func rememberRecorder(_ device: String) throws {
        try lock.withLock {
            let marker = try forgottenMarker(device)
            guard try isForgotten(marker) else { return }
            try FileManager.default.removeItem(at: marker)
            try LocalFiles.syncDirectory(marker.deletingLastPathComponent())
        }
    }

    /// Needs no file contents, so it also works while the iPhone is locked.
    public func isRecorderForgotten(_ device: String) throws -> Bool {
        try lock.withLock { try isForgotten(forgottenMarker(device)) }
    }

    public func forgottenRecorders() throws -> Set<String> {
        try lock.withLock {
            let directory = root.appendingPathComponent("offload-index/forgotten")
            try LocalFiles.checkPath(directory)
            guard try LocalFiles.exists(directory) else { return [] }
            var devices: Set<String> = []
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) where !name.hasPrefix(".") {
                let device = String(name.dropLast(".json".count))
                guard name.hasSuffix(".json"), try isForgotten(forgottenMarker(device)) else { throw CoreError.corruptLedger }
                devices.insert(device)
            }
            return devices
        }
    }

    private func isForgotten(_ marker: URL) throws -> Bool {
        try LocalFiles.checkPath(marker)
        guard try LocalFiles.exists(marker) else { return false }
        guard try FileManager.default.attributesOfItem(atPath: marker.path)[.type] as? FileAttributeType == .typeRegular else {
            throw CoreError.unsafePath
        }
        return true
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
                let leaf = file.deletingPathExtension().lastPathComponent.split(separator: "-")
                if ["recovery", "quarantine", "evidence"].contains(name) || leaf.count != 2 ||
                    UInt32(leaf[0]) == nil || UInt32(leaf[0]) == entry.index || leaf[1] == Substring(entry.sha256) { return true }
            }
            if let failure { throw failure }
        }
        return false
    }
}
