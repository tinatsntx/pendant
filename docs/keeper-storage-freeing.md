# Wiring storage freeing into Pendant Keeper

Tina approved **Phone copy + iCloud Backup** on 2026-12-02. The raw pages and ledger belong in the encrypted device backup. A 24-hour delay gives iOS a backup opportunity. Keeper can check file eligibility for backup. Only iOS knows whether a particular backup finished.

The integrated candidate uses the coordinator, separate ordinary and token-based packet paths, the backup policy, and the Apple Opus verifier. The sections below describe the integration contract. The ordinary sync command enum contains only status, batch start and batch stop.

## Target and launch

1. Add `StorageFreeing.swift`, `StorageFreeingDecoder.swift`, `StorageFreeingRadio.swift`, and `StorageFreeingViews.swift` from `ios/PendantKeeper/App` to the Keeper app target. In `project.pbxproj`, give each a `PBXFileReference` under the App group and a `PBXBuildFile` in the app's `PBXSourcesBuildPhase`. Both schemes use that app target. SwiftPM discovers the new Core files and Keeper package sources automatically. Include the new file-policy tests in the Xcode test target if running them with that scheme.
2. In `SyncEngine.live` in `PendantKeeperApp.swift`, use the canonical Application Support and Documents roots. Install the adapter as the file policy for **both** the sync journal and the archive. After opening/recovering the archive on unlock, run `migrateExistingArchive()` on the serialized archive queue once, including on upgrade. Surface any error and keep freeing locked. Preserve the existing file protection settings.

```swift
let policy = KeeperArchiveBackupPolicy(support: directory,
    documents: URL.documentsDirectory.resolvingSymlinksInPath(), flags: DeviceBackupFlags())
let store = SyncJournalStore(directory: directory, policy: policy)
// In openArchive(unlocked):
let library = try KeeperArchive(root: directory.appending(path: "Archive"),
                               protectedDataAvailable: unlocked, policy: policy)
if unlocked { try policy.migrateExistingArchive() }
```

3. In `SyncJournalStore.persistRecorder`, `load` (the unreadable-journal evidence copy) and `commit`, replace each `DurableReplacement.write(bytes, to: path, protection: policy.journalProtection)` with `try policy.writeSyncMetadata(bytes, to: path)`, using the same encoded bytes and destination as today. An atomic replacement creates a new inode. The helper sets exclusion on that inode before fsync and rename. Retain the existing `prepare` calls. The adapter prevents them from excluding the common parent again. Derived Audio, Transcript Library, export staging, Documents/Exports and the deletion journal stay excluded. The migration clears inherited and explicit legacy exclusions on raw pages and ledger files.
4. **Info.plist and Info-Provisioning.plist require zero changes for backup.** iOS uses the URL resource flag on each file or directory. Keep existing Bluetooth permissions, background modes, and file-sharing settings. Backup policy requires no network or iCloud container entitlement.
5. On the main actor retain one coordinator for the lifetime of this open archive. Use the module-local KeeperFreeing adapter, which confines the privileged import and coordinator calls to StorageFreeing.swift. Publish its notice and state into the normal engine UI. Restore any saved notice on launch. When foregrounded, show anomalies as an alert. For an unattended sync, retain the visible notice until the owner returns.

```swift
let freeing = try KeeperFreeing(archive: library.archive,
    verifyAudio: KeeperPageDecoder.verifies,
    prepareBackup: { try policy.apply() },
    notify: { [weak self] message in self?.storageFreeingNotice = message })
```

## SyncEngine and radio ownership

Keep the existing serial archive queue, physical-peripheral checks, generation UUID, stop handshake and recovery journal. Reserve the radio exclusively from the successful sync through the ACK check. Defer ordinary background scheduling and other writes for that interval.

- Create a `StorageFreeingBatch(scope:connection:)` when starting **each** batch. Build the scope with the actual peripheral UUID, the current correlated status session, and the archive epoch used for capture. Main's primary epoch is `KeeperArchive.epoch`; a repaired row cannot cover the requested scope. A delivered page may carry an earlier session than the status. The witness binds each index to the session in its own hashed bytes, and planning and the pre-write recheck read that page under its own session scope. Sessions must not decrease as the index grows, and none may exceed the status session.
- Call `batch.receive(data)` for **every** reassembled notification before routing, including notifications received while stopping. Continue normal durable ingestion of all pages. The witness compares original envelope hashes and retains unexpected deliveries.
- Create `StorageFreeingStatus(payload:scope:connection:requestID:)` in the matching radio callback, using the ID actually returned by `send(.status)` and the current connection generation. It enforces Keeper's correlated OFF and storage parser. Ignore unrelated status responses. Fail the current operation on a malformed matching response. Retire outstanding continuations on timeout or disconnect.
- Before the first page of **every** sync is archived, pass its correlated OFF preflight status to `freeing.observeSyncStatus(_:recorder:session:requestID:)`, also while the iPhone is locked if the coordinator is loaded. It has no write capability. A status at or below a confirmed deletion of that recorder records a redelivery hold for that recorder. A status whose oldest index is above a held boundary clears that hold, and a verified empty status with every slot free clears all of that recorder's holds. Either kind of status also settles that recorder's earlier unconfirmed outcomes. An error here never stops the sync: show it and continue.
- Pass every notification from the target recorder to `freeing.observeDelivered(_:recorder:)` before routing it, in every phase. A delivered page at or below any confirmed deletion of that recorder records a redelivery hold before the page can be archived. A batch that is later rejected, or a connection that drops before STOP, cannot skip it. Page indices of every session of a recorder share one index space, so the check covers every confirmed session of that recorder.
- If `state.json` cannot be saved, an observation does not throw. The change stays in memory, `unsavedHoldDevices` names the recorder so maintenance keeps its pages, and the permit is revoked with a notice. Planning and writes refuse until a later save succeeds, which writes everything memory held and clears the fault. Freeing then needs another supervised trial. After a relaunch the in-memory hold is gone, and the next status from that recorder records it again.
- In `confirmStop`, finish the witness with the matched stop status. In the storage-freeing path, defer the current immediate disconnect until the prior archive work drains and `finishSync` durably records a complete, clean, gap-free result. Abort on malformed notifications, conflicts, out-of-window pages or interrupted cleanup. An unexpected storage delivery on the reserved, quiescent connection calls `try freeing.reportAnomaly(...)`; include its index/identity and preserve bytes through the normal evidence route. Apply the same reporting to a poisoned witness even when normal sync cannot complete.
- The device backup excludes this journal. After a restore to another iPhone, no confirmed boundary survives, and iOS gives the same Pendant a new peripheral UUID. Pages of the old identity stay on the phone until the owner forgets it (offload rule R2 in `keeper-storage-integration.md`). Such pages cannot enter an ACK on the new UUID.
- Call the following sequence on that reserved connection. A regular successful sync establishes page ages even before qualification. Only an owner-confirmed action supplies `supervisedTrial: true`. If there is no eligible range, inform the owner and finish normally.

```swift
try witness.finish(stopStatus)
// Once the sync journal commit succeeds, the engine delegates to the SPI adapter.
let performed = try await freeing.afterSync(witness, supervised: ownerRequestedTrial, on: link,
    validate: { try self.checkReservation(link, supervised: ownerRequestedTrial) },
    submitted: self.refreshFreeingState,
    observe: { after in try await self.observeFollowingBatch(after, on: link) })
```

`readFreshStorageStatus`, `writeOnReservedRadio`, and `captureFollowingBatch` correspond to KeeperFreeingConnection.readStatus(), KeeperFreeingConnection.write(_:), and SyncEngine.observeFollowingBatch(_:on:). The status hook issues a new request on every call, awaits the matching reply, and constructs the status at receipt. A transport timeout/disconnect throws the transport error. A malformed or inconsistent matched observation throws `StorageFreeingError.unexpectedStatus`. The batch hook starts a fresh, unfiltered batch on the confirmation connection, ingests all deliveries, requests stop, drains pending captures, and returns the witness finished with a new correlated OFF status. Never create a witness from saved ledger rows, deduplicated sync counters, or cached status.

## KeeperBluetooth packet boundary

Preserve the three-command `KeeperCommand` enum and the existing byte allowlist. Extend the radio protocol with a **typed synchronous** submit method. Keep the connection's independently tracked live scope and generation in the radio. Clear both when retiring or disconnecting. Maintain them from correlated status, never from a token. A body inside `KeeperBluetooth` can use the following new overload directly.

```swift
guard !closing, let p = target, p.state == .connected, let tx, rx?.isNotifying == true,
      let scope = liveScope, let generation = liveGeneration,
      pending.isEmpty, index < UInt32.max else { throw StorageFreeingError.wrongConnection }
try KeeperWriteBoundary.send(token, scope: scope, connection: generation, index: index,
                             peripheral: p, characteristic: tx)
index += 1
pending.append(.storageFree)
```

Change the private pending FIFO element from `KeeperCommand` to a local enum with `.command(KeeperCommand)` and `.storageFree`; ordinary sends append `.command(command)`. In `didWriteValueFor`, retain the current peripheral/characteristic checks, pop exactly once, and dispatch the matching event. For `.storageFree`, resolve the ATT completion waiter or its error. The next status hook waits for this callback before sending GET. The ATT callback alone never confirms deletion. Submit on the delegate actor, synchronously inside the coordinator callback. Queuing an escaping token or encoded packet would break the connection and archive guarantees. The typed sink additionally checks the current peripheral, service, characteristic and maximum packet size.

## Relaunch, owner controls and acceptance

- If `freeing.needsReconciliation`, service Keeper's existing batch-stop cleanup first. Reconnect to the pending recorder (exposed as `freeing.pendingScope`), read fresh status, and call `try await freeing.reconcile(readStatus:observeBatch:)`. This API cannot transmit an ACK. Present pending, confirmed or abandoned status to the owner. A conclusive anomaly locks freeing until another owner-initiated trial. A kill during the trial’s follow-up batch also locks freeing because that observation may already have seen a redelivery.
- In settings embed `StorageFreeingSettings(hasPassedTrial:pending:ownerWantsAutomatic:canStartTrial:notice:setAutomatic:startTrial:)`. Bind to the coordinator's properties; call `setAutomatic(_:)` immediately, present thrown errors, and refresh observable state after each change. Start a foreground supervised sync only after the view's destructive confirmation. Recheck enablement after returning from any await. An explicit OFF survives confirmation and relaunch. A separately synced permit is required for automatic writes. The coordinator revokes it if saving the OFF setting or the journal fails, so relaunching an older enabled state still requires a new supervised trial.
- For a normal session change on the qualified recorder/epoch, capture a new complete window under that session. Its oldest pages may still belong to the earlier session. Fresh status, intent, suffix comparison and final submission must agree on the exact live status scope, and the token stays bound to it. Each page must match its own session's archived copy. A confirmed write records the boundary for every session whose pages it freed. Each session's boundary rejects redelivery. An index wrap or ambiguous sequence epoch requires a newly established epoch and a new trial.
- The defaults retain 64 pages, limit the supervised trial to 32 and limit a later automatic write to 128 pages. The full observed window must match the archive while planning. Immediately before submission Core re-reads the deletion prefix and retained margin under the archive lock. A live plan expires within 30 seconds of the completed batch, and the final status/grant within five seconds of RX. Slow verification safely defers the write. Replacing a primary or configured second copy restarts its verified age.
- On the Mac, build and test both schemes. On a physical iPhone check strict Opus validation, resource flags after upgrade and journal replacement, a device-backup restore, background/lock timing, and the owner's supervised trial. Firmware supplies no atomic compare-and-delete operation: the final OFF/status-to-write interval still depends on the recorder keeping that session/window stable. Preserve that physical result with the export and journal.
