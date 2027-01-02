import Foundation
@_spi(KeeperStorageFreeing) import PendantCore

/// No page contents or saved proof for later storage writes. The structural
/// flags can explain a refusal and avoid repeating a transfer. The displayed
/// layout and tags never drive synchronization or authorization.
struct OldestPageReport: Equatable, Sendable, Codable {
    let classification: PageClassification
    let encryptedAudio: Bool
    let hasPackets: Bool
    let layout: FlashPage.PacketlessLayout?
    let deviceReport: Bool
    let tags: [UInt8]

    init(_ bytes: Data) {
        let page = FlashPage(storageBuffer: bytes)
        classification = page.classification
        encryptedAudio = page.hasEncryptedAudioRecord
        hasPackets = !page.frames.isEmpty
        layout = page.packetlessLayout
        deviceReport = page.isReplayDevicePage
        tags = page.recordingFieldTags
    }

    var persistentIssue: OldestPageIssue? {
        guard !deviceReport else { return nil }
        if encryptedAudio && classification == .suspectedEncrypted { return .encryptedAudio }
        guard !hasPackets, !encryptedAudio,
              classification == .unverified || classification == .suspectedEncrypted else { return nil }
        return .unsupportedFormat
    }

    var description: String {
        "class=\(classification.rawValue) encryptedAudio=\(encryptedAudio) packets=\(hasPackets) layout=\(layout?.rawValue ?? "n/a") deviceReport=\(deviceReport) tags=\(tags)"
    }
}

/// A read-only explanation of a stop at the oldest page. No file contents,
/// authorization token, radio connection or permission to release a page.
enum OldestPageIssue: String, Sendable {
    case missing, differentArchive, laterSession, multipleCopies, unverified, noAudio, possiblyEncrypted, malformed
    case encryptedAudio, unsupportedFormat, needsDeviceReplay

    /// Only immutable ledger conflicts can justify spacing repeated downloads.
    /// A missing page or changing recorder session may be fixed on the next try.
    var repeatedDownloadCannotResolve: Bool {
        switch self {
        case .multipleCopies, .differentArchive, .noAudio, .encryptedAudio, .unsupportedFormat, .malformed: true
        // An older build's "possiblyEncrypted" could be a recognizable device report.
        case .unverified, .missing, .laterSession, .possiblyEncrypted, .needsDeviceReplay: false
        }
    }

    func explanation(page: UInt32) -> String {
        let number = page.formatted()
        switch self {
        case .missing: return "Keeper can’t find page \(number) in this Pendant’s saved index. Sync again with the same Pendant nearby."
        case .differentArchive: return "The saved record for page \(number) belongs to a different or repaired archive."
        case .laterSession: return "The saved copy of page \(number) comes from a later recording session than the Pendant reported."
        case .multipleCopies: return "Different recording sessions or archive versions use page \(number). Keeper can’t safely choose which copy to use."
        case .unverified: return "The saved record for page \(number) hasn’t been verified."
        case .noAudio: return "Keeper saved page \(number) but found no audio it could verify on that page."
        case .possiblyEncrypted: return "An earlier check couldn’t identify page \(number). Sync once with this iPhone unlocked to check its format."
        case .encryptedAudio: return "Page \(number) contains an encrypted audio record. Keeper can’t verify the audio and will keep the page."
        case .unsupportedFormat: return "Keeper saved page \(number) but can’t safely identify its format. Keep the original and save a backup."
        case .needsDeviceReplay: return "Page \(number) contains a device report. Keeper needs an exact match from a complete download before clearing it."
        case .malformed: return "Keeper couldn’t read the format of the saved copy of page \(number)."
        }
    }

    /// Inspect the committed index and, where necessary, one verified local
    /// primary. The Core planner still owns every eligibility check.
    static func inspect(archive: Archive, device: String, epoch: String, sessionLimit: UInt32,
                        index: UInt32) throws -> Self? {
        var saved: LedgerEntry?
        var multiple = false
        try archive.forEachEntry { entry in
            guard entry.index == index, entry.scope.device == device else { return }
            if let saved, saved != entry { multiple = true }
            else { saved = entry }
        }
        guard let saved else { return .missing }
        if multiple { return .multipleCopies }
        guard saved.scope.epoch == epoch else { return .differentArchive }
        guard saved.scope.session <= sessionLimit else { return .laterSession }
        guard saved.verified else { return .unverified }
        switch saved.classification {
        case .noAudio: return .noAudio
        case .malformed: return .malformed
        case .audio: return nil
        case .suspectedEncrypted, .unverified:
            let page = FlashPage(storageBuffer: try archive.inspectLocalPrimary(saved))
            guard page.index == saved.index, page.session == saved.scope.session,
                  page.classification == saved.classification else { return .unverified }
            if page.hasEncryptedAudioRecord { return .encryptedAudio }
            if page.isReplayDevicePage { return .needsDeviceReplay }
            return page.frames.isEmpty ? .unsupportedFormat : nil
        @unknown default: return .unverified
        }
    }
}

/// Read-only results. This cannot be converted into a storage-freeing plan.
struct InterruptedCopyReview: Equatable, Sendable {
    static let limit = Archive.maximumPendingFiles
    let recorder: UUID
    let copies: [Archive.PendingCopy]

    var matched: Int {
        copies.count { $0 == .page || $0 == .route || $0 == .lookup }
    }

    var matchesAll: Bool { !copies.isEmpty && matched == copies.count }
    var requiresLocalRepair: Bool { copies.contains(.empty) || copies.contains(.sizeLimit) }
    // Re-downloading an identical window cannot change a local size limit.
    // This only informs the bounded retry hold after a completed, failed check.
    var unresolvedAfterComparison: Bool {
        (copies.contains(.unmatched) || requiresLocalRepair) &&
        !copies.contains(.inaccessible) && !copies.contains(.notLocal)
    }
    var title: String {
        if copies.count == 1 {
            return matchesAll ? "The interrupted file matches a saved copy" : "One interrupted file still needs verification"
        }
        return "\(matched) of \(copies.count) interrupted files match saved copies"
    }

    var explanation: String {
        if matchesAll {
            return "These files match saved copies on this iPhone. Keeper keeps the interrupted files for recovery. Before clearing older pages, Auto-free checks the complete download and the Pendant’s current storage. It keeps the newest 64 pages."
        }
        if copies.contains(.inaccessible) {
            return "Keeper couldn’t read every file safely. Unlock this iPhone and check again. Auto-free stays paused."
        }
        if copies.contains(.sizeLimit) {
            return "Keeper couldn’t check every file within its limits of 4 MiB per file and 8 MiB total. Auto-free stays paused. Keep the files and save a backup."
        }
        if copies.contains(.notLocal) {
            return "A recording has moved to iCloud Drive. Keeper needs the original page on this iPhone to compare it. Try a full sync with the same Pendant nearby, then check again."
        }
        if copies.contains(.empty) {
            return "An interrupted save left no bytes to compare. Keeper can’t tell which recording it belonged to. Auto-free is paused. Keep these files and save a backup."
        }
        return "Keeper couldn’t confirm an identical saved copy for every file. A full sync can restore a missing page. If the files still don’t match, keep the archive and save a backup before investigating."
    }
}

/// Keep all privileged Core access in this file. A typealias does not export SPI members.
@MainActor
final class KeeperFreeing {
    private let core: StorageFreeingCoordinator
    var qualifiedDevice: String? { core.qualifiedDevice(in: KeeperArchive.epoch) }
    var ownerWantsAutomatic: Bool { core.ownerWantsAutomatic }
    var pendingScope: PageScope? { core.pendingScope }
    var needsReconciliation: Bool { core.needsReconciliation }
    var notice: String? { core.notice }
    var hasConfirmedFrees: Bool { core.hasConfirmedFrees }
    var faulted: Bool { core.faulted }

    init(archive: Archive, verifyAudio: @escaping (FlashPage) -> Bool,
         prepareBackup: @escaping () throws -> Void, notify: @escaping (String) -> Void) throws {
        core = try StorageFreeingCoordinator(archive: archive, verifyAudio: verifyAudio,
                                             prepareBackup: prepareBackup, notify: notify)
    }

    #if SWIFT_PACKAGE
    // The package test fixture drives Core's internal synthetic clock.
    init(testCoordinator: StorageFreeingCoordinator) { core = testCoordinator }
    #endif

    func setAutomatic(_ enabled: Bool, for recorder: UUID?) throws {
        try core.setAutomatic(enabled, for: recorder?.uuidString, epoch: KeeperArchive.epoch)
    }
    func reportAnomaly(_ detail: String) throws { try core.reportAnomaly(detail) }
    /// One durable incident, recorded once however often it is reported (Core's `reportAnomaly(_:incident:)`).
    func reportAnomaly(_ detail: String, incident: UUID) throws { try core.reportAnomaly(detail, incident: incident) }
    /// Without a coordinator: unlink the owner permit so no storage-free write can use it (Core's `revokePermit(of:)`).
    static func revokePermit(of archive: Archive) throws { try StorageFreeingCoordinator.revokePermit(of: archive) }
    /// The same before the archive has opened, from its root directory (Core's `revokePermit(in:)`).
    static func revokePermit(in archiveRoot: URL) throws { try StorageFreeingCoordinator.revokePermit(in: archiveRoot) }

    /// Even before qualification, a clean window starts the age of each verified phone copy. `validate` runs again
    /// with the fresh pre-write status before Core saves any intent, so a refusal leaves nothing pending; `confirm`
    /// runs in the same step as Core's commit of a confirmed write or a passed trial.
    func afterSync(_ batch: StorageFreeingBatch, supervised: Bool, on link: KeeperFreeingConnection,
                   validate: () throws -> Void, confirm: () throws -> Void, submitted: () -> Void,
                   observe: @MainActor (StorageFreeingStatus) async throws -> StorageFreeingBatch) async throws -> Bool {
        guard let plan = try await core.planAfterSync(batch, supervisedTrial: supervised) else { return false }
        try validate()
        guard supervised || core.automaticEnabled(for: link.scope) else { throw CancellationError() }
        try await core.perform(plan, readStatus: link.readStatus, eligible: { status in
            try validate()
            guard status.connection == link.generation, status.scope == link.scope,
                  supervised || (core.qualified(for: status.scope) && core.ownerWantsAutomatic) else {
                throw StorageFreeingError.unavailable
            }
        }, write: { token, _ in
            try link.write(token)
            submitted()
        }, observeBatch: observe, confirm: { _ in try confirm() })
        return true
    }

    func reconcile(on link: KeeperFreeingConnection, confirm: () throws -> Void,
                   observe: @MainActor (StorageFreeingStatus) async throws -> StorageFreeingBatch) async throws {
        try await core.reconcile(readStatus: link.readStatus, observeBatch: observe, confirm: { _ in try confirm() })
    }

    nonisolated static func inspectCopies(archive: Archive, recorder: UUID) throws -> InterruptedCopyReview {
        try InterruptedCopyReview(recorder: recorder, copies: archive.inspectPendingCopies(
            device: recorder.uuidString, epoch: KeeperArchive.epoch))
    }

    nonisolated static func prepareBacklogPlan(archive: Archive, device: String, epoch: String,
                                               sessionLimit: UInt32, range: ClosedRange<UInt32>,
                                               completedSyncStatusCopies: [UInt32: Data]? = nil) throws -> KeeperBacklogPlan {
        let core = try archive.prepareBacklogFreeing(device: device, epoch: epoch,
                                                     sessionLimit: sessionLimit, range: range,
                                                     completedSyncStatusCopies: completedSyncStatusCopies)
        // Run only on refusal, off the main thread, before returning the unchanged plan.
        let issue = core.eligibleCount == 0
            ? try? OldestPageIssue.inspect(archive: archive, device: device, epoch: epoch,
                                           sessionLimit: sessionLimit, index: range.lowerBound)
            : nil
        return KeeperBacklogPlan(core: core, oldestIssue: issue)
    }

    static func authorizeBacklogAck(archive: Archive, status: StorageFreeingStatus,
                                    plan: KeeperBacklogPlan, through: UInt32,
                                    keepMargin: UInt32 = 64, on link: KeeperFreeingConnection,
                                    willSubmit: () throws -> Void) throws {
        try archive.authorizeBacklogAck(status: status, plan: plan.core, through: through, keepMargin: keepMargin) { token in
            try willSubmit()
            try link.write(token)
        }
    }
}

/// Non-SPI handle over `Archive.BacklogFreeingPlan` so `@_spi(KeeperStorageFreeing)` stays confined to `StorageFreeing.swift`.
struct KeeperBacklogPlan: Sendable {
    fileprivate let core: Archive.BacklogFreeingPlan
    let oldestIssue: OldestPageIssue?
    var eligibleUpTo: UInt32? { core.eligibleUpTo }
    var eligibleCount: Int { core.eligibleCount }
    var verifiedPendingCount: Int { core.verifiedPendingCount }
}

/// The general packet allowlist stays closed to operation 7. This overload accepts
/// only the scoped capability during the coordinator's synchronous write callback.
extension KeeperWriteBoundary {
    static func send(_ token: AckBoundary.Token, scope: PageScope, connection: UUID,
                     index: UInt32, transmit: (Data) throws -> Void) throws {
        try CommandPolicy.ack(token, scope: scope, connection: connection, index: index, transmit: transmit)
    }
}

protocol BackupResourceFlags: Sendable {
    func setExcluded(_ excluded: Bool, at url: URL) throws
}

#if canImport(Darwin)
struct DeviceBackupFlags: BackupResourceFlags {
    func setExcluded(_ excluded: Bool, at url: URL) throws {
        func current() throws -> Bool {
            var fresh = URL(fileURLWithPath: url.path)
            fresh.removeAllCachedResourceValues()
            return try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        }
        if try current() != excluded {
            var path = url
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = excluded
            try path.setResourceValues(flags)
            guard try current() == excluded else { throw CoreError.storageFailure }
        }
    }
}
#endif

/// Installed as the existing KeeperFilePolicy. The sync journal repeatedly calls
/// excludeFromBackup on support itself. That ancestor must remain backup-eligible.
struct KeeperArchiveBackupPolicy: KeeperFilePolicy {
    let support: URL
    let documents: URL
    let flags: any BackupResourceFlags
    let journalProtection: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication

    func excludeFromBackup(_ directory: URL) throws {
        if directory.resolvingSymlinksInPath().standardizedFileURL.path ==
            support.resolvingSymlinksInPath().standardizedFileURL.path {
            try apply()
        } else {
            try flags.setExcluded(true, at: directory)
        }
    }

    /// On first open after unlock, migrate any explicit exclusions left on older
    /// archive children. New raw/ledger files inherit eligibility from their parents.
    func migrateExistingArchive() throws {
        try apply()
        for name in ["raw", "ledger", "offload-index", "clock-holds"] {
            let directory = support.appending(path: "Archive").appending(path: name)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            var failure: Error?
            #if canImport(Darwin)
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isExcludedFromBackupKey]
            #else
            let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
            #endif
            guard let walk = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys,
                errorHandler: { _, error in failure = error; return false }) else { throw CoreError.storageFailure }
            for case let child as URL in walk {
                let metadata = try child.resourceValues(forKeys: Set(keys))
                guard metadata.isSymbolicLink != true, metadata.isRegularFile == true || metadata.isDirectory == true else {
                    throw CoreError.unsafePath
                }
                #if canImport(Darwin)
                if flags is DeviceBackupFlags, metadata.isExcludedFromBackup == false {
                    continue
                }
                #endif
                try flags.setExcluded(false, at: child)
            }
            if let failure { throw failure }
        }
    }

    /// True only when `error` is a not-found error and a no-follow lookup confirms nothing exists at `url` any more.
    /// Every other error, such as permission denied, propagates; an entry that still exists keeps every check,
    /// including the symbolic-link refusal.
    static func vanished(_ url: URL, after error: Error) -> Bool {
        // `attributesOfItem` is an lstat: it never follows a final link.
        vanished(after: error) { _ = try FileManager.default.attributesOfItem(atPath: url.path) }
    }

    /// `lstat` throws only if the no-follow lookup fails. A lookup that fails for any reason but not-found, such as
    /// permission denied on the parent, does not show the entry is gone.
    static func vanished(after error: Error, lstat: () throws -> Void) -> Bool {
        guard isNotFound(error) else { return false }
        do {
            try lstat()
            return false
        } catch {
            return isNotFound(error)
        }
    }

    static func isNotFound(_ error: Error) -> Bool {
        let error = error as NSError
        switch error.domain {
        case NSCocoaErrorDomain: return error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError
        case NSPOSIXErrorDomain: return error.code == Int(ENOENT)
        default: return false
        }
    }

    func apply() throws {
        let files = FileManager.default
        let support = self.support.resolvingSymlinksInPath().standardizedFileURL
        let archive = support.appending(path: "Archive")
        // Set exclusions before clearing the old inherited exclusion. Prepare known
        // cache roots before the media/export subsystems can populate them.
        for path in [support.appending(path: "Derived Audio"), support.appending(path: "Transcript Library"),
                     support.appending(path: "ExportStaging"), documents.appending(path: "Exports")] {
            try files.createDirectory(at: path, withIntermediateDirectories: true)
            try flags.setExcluded(true, at: path)
        }
        func children(_ directory: URL) throws -> [URL] {
            try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
        }
        for child in try children(support) where child.lastPathComponent != "Archive" {
            do {
                guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw CoreError.unsafePath
                }
                // Owner decision 2026-12-02: AI chats, kept suggestions and the owner's model config are
                // her own input and go into the device backup. Rebuildable AI caches stay excluded.
                let isDirectory = try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                let assistant = isDirectory && child.lastPathComponent == "Assistant Library"
                try flags.setExcluded(!assistant, at: child)
            } catch let error where Self.vanished(child, after: error) {
                // Another writer's durable replacement renamed or removed its `.pending-*` temporary (or any other
                // entry) after the listing. A file that no longer exists needs no flag; its replacement inherits.
                continue
            }
        }
        if files.fileExists(atPath: archive.path) {
            guard archive.standardizedFileURL.path == archive.resolvingSymlinksInPath().path else {
                throw CoreError.unsafePath
            }
            let journal = archive.appending(path: "storage-freeing")
            try files.createDirectory(at: journal, withIntermediateDirectories: true)
            for child in try children(archive) {
                let included = ["raw", "ledger", "offload-index", "clock-holds"].contains(child.lastPathComponent)
                do {
                    guard try child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                        throw CoreError.unsafePath
                    }
                    if included {
                        guard try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
                              child.standardizedFileURL.path == child.resolvingSymlinksInPath().path else { throw CoreError.unsafePath }
                    }
                    try flags.setExcluded(!included, at: child)
                } catch let error where !included && Self.vanished(child, after: error) {
                    // A transient entry, such as a `.pending-*` temporary, disappeared after the listing.
                    continue
                }
            }
            try flags.setExcluded(false, at: archive)
        }
        try flags.setExcluded(false, at: support)
    }
}


extension KeeperFilePolicy {
    /// Use at all three sync journal replacement sites, including corruption evidence.
    func writeSyncMetadata(_ bytes: Data, to url: URL) throws {
        try DurableReplacement.writePrepared(bytes, to: url, protection: journalProtection,
                                             prepareTemporary: { try excludeFromBackup($0) })
    }
}

enum StorageTransportError: LocalizedError {
    case timedOut
    var errorDescription: String? { "The recorder did not complete the requested write or status check in time." }
}

/// Exclusive ownership of a single physical connection. A GET completes only after
/// both its own ATT callback and its matching status. The RX timestamp stays intact.
@MainActor
final class KeeperFreeingConnection {
    let scope: PageScope
    let generation: UUID
    private let radio: any KeeperRadio
    private let scheduler: any SyncScheduler
    private let timeout: TimeInterval
    private let allowBacklogStatus: Bool
    private(set) var failure: Error?
    private var timer: (any SyncTimer)?
    private var awaitingWrite = false
    private var writeWaiter: CheckedContinuation<Void, Error>?
    private var statusWaiter: CheckedContinuation<StorageFreeingStatus, Error>?
    private var request: UInt32?
    private var reply: StorageFreeingStatus?
    private var wroteStatus = false
    private var batchWaiter: CheckedContinuation<StorageFreeingBatch, Error>?
    var observing: Bool { batchWaiter != nil }

    init(scope: PageScope, generation: UUID, radio: any KeeperRadio, scheduler: any SyncScheduler,
         timeout: TimeInterval, allowBacklogStatus: Bool = false) {
        self.scope = scope
        self.generation = generation
        self.radio = radio
        self.scheduler = scheduler
        self.timeout = timeout
        self.allowBacklogStatus = allowBacklogStatus
    }

    private func armTimeout() {
        timer?.cancel()
        timer = scheduler.after(timeout) { [weak self] in self?.invalidate(StorageTransportError.timedOut) }
    }

    func invalidate(_ error: Error) {
        failure = failure ?? error
        timer?.cancel()
        writeWaiter?.resume(throwing: error)
        writeWaiter = nil
        statusWaiter?.resume(throwing: error)
        statusWaiter = nil
        batchWaiter?.resume(throwing: error)
        batchWaiter = nil
        request = nil
        reply = nil
    }

    func write(_ token: AckBoundary.Token) throws {
        try Task.checkCancellation()
        if let failure { throw failure }
        try radio.writeStorageFree(token)
        awaitingWrite = true
    }

    func didWriteStorageFree() {
        awaitingWrite = false
        writeWaiter?.resume()
        writeWaiter = nil
    }

    func readStatus() async throws -> StorageFreeingStatus {
        if let failure { throw failure }
        try Task.checkCancellation()
        armTimeout()
        defer { timer?.cancel() }
        if awaitingWrite {
            try await withCheckedThrowingContinuation { writeWaiter = $0 }
        }
        if let failure { throw failure }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            statusWaiter = continuation
            wroteStatus = false
            do { request = try radio.write(.status) }
            catch { invalidate(error) }
        }
    }

    func didWriteStatus(_ id: UInt32) {
        guard request == id else { return }
        wroteStatus = true
        completeStatus()
    }

    func receive(_ payload: Data) throws {
        guard let request else { return }
        do {
            guard try StorageFreeingStatus.matchesResponse(payload, requestID: request) else { return }
            guard reply == nil else { throw StorageFreeingError.unexpectedStatus }
            if allowBacklogStatus {
                let state = try StorageState(payload: payload)
                let liveScope = try PageScope(device: scope.device, session: state.session, epoch: scope.epoch)
                reply = try StorageFreeingStatus(backlogPayload: payload, scope: liveScope, connection: generation, requestID: request)
            } else {
                reply = try StorageFreeingStatus(payload: payload, scope: scope, connection: generation, requestID: request)
            }
            completeStatus()
        } catch {
            invalidate(StorageFreeingError.unexpectedStatus)
            throw StorageFreeingError.unexpectedStatus
        }
    }

    private func completeStatus() {
        guard wroteStatus, let reply, let waiter = statusWaiter else { return }
        statusWaiter = nil
        request = nil
        self.reply = nil
        waiter.resume(returning: reply)
    }

    func observe(start: () throws -> Void) async throws -> StorageFreeingBatch {
        if let failure { throw failure }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            batchWaiter = continuation
            do { try start() }
            catch { invalidate(error) }
        }
    }

    func finishObservation(_ batch: StorageFreeingBatch) {
        let waiter = batchWaiter
        batchWaiter = nil
        waiter?.resume(returning: batch)
    }
}
