# Keeper recording storage integration

Tina approved iCloud Drive for older raw recordings on 2026-12-02. The default is 30 days, adjustable from 7 through 365. Recording identity, timing and page hashes remain on the phone so existing transcript, summary and search links continue to work. An index-only export lists cloud originals by path and SHA-256. A complete export waits for the originals and hashes them before publication.

## Connect the concurrent Keeper branches

1. Keep one `KeeperStorageOffload` per open `KeeperArchive` in `SyncEngine`. Set it when the library is initially supplied or opened, and release it when the library closes. Use the deletion branch's existing M4 disposition check below. The storage hook also reads the digest-wrapped `storage-freeing/state.json` and outcome files written by `StorageFreeingCoordinator`. It holds each pending or unconfirmed recorder/session/epoch window and rechecks the state bytes before unlink.

   ```swift
   storage = KeeperStorageOffload(library: library) { _ in
       switch try library.archive.ackTrialDisposition() {
       case .none, .confirmed: return true
       case .pending, .abandoned: return false
       }
   }
   ```

   On the supplied `5f618c5` base the ACK encoder is unavailable and there is no automatic-deletion journal. There, use `KeeperStorageOffload(library: library, journalAllowsRemoval: { _ in true })`. Use the deletion branch's journal check as soon as that writer is present.

2. At the end of a completed sync in `SyncEngine`, after correlated STOP and the durable journal transition, submit `try storage.runMaintenance(deadline: Date().addingTimeInterval(5))` to the engine's existing serial `work` queue. On the main actor, finish or cancel the deletion lane's `planAfterSync`, `perform`, and `reconcile` tasks first. Set a maintenance-in-progress flag before submission and clear it in the completion callback. Defer new deletion plans, owner trials and reconciliation while the flag is set. Use the same gate for background processing. This closes the race with a new intent during the final cloud check. Coalesce duplicate submissions. After successful maintenance, call `library.notifyConsumers()` and refresh the Archive summary on the main actor.
3. Register a `BGProcessingTask` for `com.tinatsntx.pendantkeeper.storage` during app launch. Add `processing` to `UIBackgroundModes` and that identifier to `BGTaskSchedulerPermittedIdentifiers` in the autosync lane's plists. The supplied `Info-iCloud.plist` already includes both. Carry the autosync lane's other plist changes into this plist, including any other permitted task identifiers. Submit a `BGProcessingTaskRequest` with `requiresExternalPower = true` and `requiresNetworkConnectivity = true`. Resubmit for the following opportunity when a task starts. After opening the unlocked library, submit the same maintenance call on `work` with a bounded deadline. Give the BG task an expiration handler that cancels a shared Foundation `Progress`. Pass `shouldContinue: { !progress.isCancelled }` to the hook, and call `setTaskCompleted(success:)` once on completion or failed open. Each successful page has its own synced receipt. The next pass resumes after the last attempted route.
4. In `KeeperViews.swift`, insert the following in `ArchiveTab`'s `List`, immediately after the “On this iPhone” section. Add `complete: Bool = false` to `SyncEngine.exportArchive(documents:)` and forward it to `library.export(documents:staging:extra:complete:)`. Keep the existing export button as the index-only option. Disable the complete export action while the engine is syncing or exporting.

   ```swift
   if let storage = engine.storage {
       StorageOffloadSection(storage: storage) {
           engine.exportArchive(documents: .documentsDirectory, complete: true)
       }
       .disabled(engine.exporting || engine.phase != .idle)
   }
   ```

5. The additive project edit is included. The app Sources phase contains `StorageOffload.swift`, `StorageOffloadViews.swift`, and `ICloudRecordingStore.swift`. The test Sources phase contains `StorageOffloadTests.swift`. Project, app, and test targets each have one new configuration named `PendantKeeper-iCloud`. Only the new app configuration defines `KEEPER_ICLOUD`, uses `Info-iCloud.plist`, and sets `CODE_SIGN_ENTITLEMENTS` to `App/PendantKeeper-iCloud.entitlements`. Preserve these additions when combining the autosync project edits. SwiftPM discovers `ArchiveOffload.swift` in PendantCore automatically.

6. In the deletion branch's `StorageFreeing.swift`, include `offload-index` alongside `raw` and `ledger` in both `migrateExistingArchive()` and `apply()`. Device backup then retains the receipt and timing metadata needed to locate Drive originals after restore. When combining the `Archive.swift` hooks, keep the deletion lane's explicit `readVerified(..., using: local)` reads physical. Only the ordinary content resolver should fetch Drive bytes. An offload receipt supplies historical coverage; the phone-copy age checks and independent-copy checks still require their original evidence.

## Signing and device verification

For the Personal Team install, select **PendantKeeper** or **PendantKeeper-Provisioning**. Derived-file cleanup runs when the host invokes maintenance. Older originals stay local while the Drive container is unavailable.

Cleanup retains an interrupted export if its raw pages or recovery evidence cannot be matched byte-for-byte to a readable local source. This protects a staging folder that has become the last readable copy.

For offload, enroll in the Apple Developer Program, select the enrolled team, register the app ID with iCloud Documents and associate the iCloud container, then select **PendantKeeper-iCloud** in Xcode. Sign in to the intended Apple Account on the phone and enable iCloud Drive. The container ID defaults to `iCloud.com.tinatsntx.pendantkeeper`. If the team uses another ID, change it together in the entitlements, `Info-iCloud.plist`'s `NSUbiquitousContainers` dictionary and `ICloudRecordingStore.containerIdentifier` before the first offload. Existing uploaded pages belong to the original container.

Build and test all three schemes on the Mac. With synthetic old pages on a signed iPhone, observe the account and upload status, verify the page and its neighboring manifest in Files, and confirm that an interrupted or offline upload keeps the local raw bytes. With upload complete, confirm the Archive storage totals and device cache eviction. Open the recording, request its download, play it, open its transcript, and verify both export modes on a computer. Exercise account sign-out, low storage and a BG task expiration. The uploaded Drive document is the retained original; deleting or editing it separately in Files affects subsequent downloads. The base Keeper also excludes its Application Support archive from device backup.
