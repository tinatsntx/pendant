# Pendant left downloading: recovery, root cause and missing pages

Starting at the latest by Dec 3, 11:40 pm (Chicago time), every Keeper preflight was refused with "Pendant reported downloads on, mode 1". The evidence comes from the owner's phone running build 87fdd41, which is 9f5298f plus diagnostics. This note records the fix on `ios/downloads-on-recovery` and what the code and docs can and cannot explain. Line numbers refer to this branch unless a commit is named.

## The refused reply

A typical refused reply: `5:len 64 {5.2:len 0 5.3:len 3 {5.3.1=5000} 5.4=20 5.5:len 22 {5.5.1=2801689 5.5.2=2824690 5.5.3=272740 5.5.4=72231 5.5.5=95232} 5.6=1 5.7:len 2 {5.7.1=2} 5.8=1 5.9:len 21 {...}} 6:len 6 {6.1=571422364}`.

The pinned pendant-cli schema is `proto/server.proto` at `5e0eace`. Under it, the reply reads as follows:

- **Status field 6 = 1.** This is `PENDANT_SYNC_MODE_BLE_BATCH` (lines 8–13). The other values are 0 OFF, 2 BLE realtime and 3 Wi-Fi.
- **Response.** The response echoes Keeper's request ID.
- **Storage.** Oldest page 2801689, newest 2824690, current session 272740, 72,231 of 95,232 pages free. That is 23,001 occupied slots, about 24%.
- **Unsolicited messages.** The unsolicited top-level field 7 is `battery_status` (`PendantAllMsg`, line 135ff). Keeper ignores it.

`confirmsBatchStopped` refused the reply correctly. At 87fdd41, the preflight (`SyncEngine.swift:1268–1283` in that commit) refused and waited for its timeout. A stop was sent only when the journal held a possibly active batch, so a Pendant left in batch mode outside Keeper blocked every attempt.

## Fix

When a preflight reply has all of the following:

- it is correlated (the same envelope, response and request-ID checks as `confirmsBatchStopped`);
- it is otherwise schema-valid with a valid storage status whose occupied-slot count fits its bounds (`TrialStorageSnapshot.agreesWithOccupiedSlots`, the check Keeper already applies elsewhere, under the open or inclusive reading of `newest`);
- it reports a known non-OFF mode, 1…3, as checked by `TrialStorageSnapshot.correlatedDownloadsOnMode` (`PendantCore/FlashPage.swift`);
- no batch is journaled, no recovery is pending, and no batch or storage reservation is open;

then `SyncEngine.refusedPreflight` (`SyncEngine.swift:1460`) does the following:

1. It writes `foundDownloadsOn` to the journal, durably, before any command (`SyncJournalStore.recordDownloadsOnRecovery`, refused while a batch is journaled).
2. It sends the existing `stopBatch` command as the attempt's one recovery STOP (`downloadsOnStopUsed`, set at line 1472 and reset only when the attempt ends at line 2061).
3. On the STOP write, it sends a new status request (line 1340). Only a reply to that request that passes the unchanged `confirmsBatchStopped` continues. Keeper records `downloadsOnStopConfirmed` and runs the ordinary preflight and batch, which writes its own `batchRequested` before START. Recovery stays in effect until then: right after the durable `batchRequested` entry, `startBatch` drops every incomplete multipart message on the connection (`KeeperRadio.discardPartialMessages`, line 1510) and ends recovery, before any radio event can arrive. Nothing is persisted until the Pendant acknowledges the START write (see **One rule for persisting radio traffic** below).
4. Otherwise the attempt fails. Either a correlated refusal of the post-STOP status ends it at once, or the stop timeout does, or another exit does: the owner's Stop, background expiry, a disconnect, a failed STOP or status write, or a malformed fragment. `downloadsOnStopUnconfirmed` is recorded, partial messages are dropped, and an automatic attempt counts as a failure with the usual backoff (5, 10, 20 … minutes). The next attempt gets its own single recovery STOP.

**The STOP rule.** Each sync attempt sends at most one recovery STOP. That limit is separate from the normal STOP that ends a batch Keeper journaled, and it never counts or limits that STOP. A recovered attempt that goes on to sync therefore writes two STOPs: the recovery STOP before any batch is journaled, then its own batch's STOP. `testDownloadsLeftOnGetsOneRecoveryStopThenConfirmedOffThenTheBatchEndsWithItsOwnStop` checks exactly that sequence: status, STOP, status, START, STOP, status.

Several cases get no STOP and are refused as before:

- an unknown mode;
- a reply that is not correlated;
- a reply with an unknown status field or invalid storage;
- status without a response.

Pages that arrive while the stop takes effect are not captured, because no batch is journaled. They are logged at most five times per attempt as unexamined replies. Nothing is persisted, acknowledged or freed. The M3 trial showed that batch downloads are repeatable, so the following batch delivers the same pages again.

Review findings tightened this:

- **Recovery lasts until START is written.** After a confirmed OFF, the preflight waits asynchronously for archive readiness before the journaled START. Recovery now stays in effect through that wait (`DownloadsOnRecovery.offConfirmed`): nothing arriving is captured or persisted, and a malformed fragment ends the attempt without an evidence write. `startBatch` ends recovery only after archive readiness and the durable `batchRequested` entry. A batch stopped before its START is acknowledged (background time running out, or a START write that throws or fails) keeps nothing that arrives during its STOP (`testBackgroundExpiryBeforeStartAfterRecoveryCapturesNothing`, `testPagesDuringAStopAfterAFailedStartWriteAreNeverArchived`, `testFailedStartOpensNoReservationAndArchivesNothingWhileDraining`). `testPartialPageDuringTheReadinessWaitNeverCompletesTheBatch` and `testMalformedFragmentDuringTheReadinessWaitWritesNothingAndSendsNoStart` hold archive readiness to keep that interval open.
- **A partial page cannot complete the next batch.** A page whose first fragments arrived during recovery stayed in the connection's fragment reassembler, so fragments received after START could complete it. Keeper now drops every incomplete message once the batch is journaled, on every path, and whenever recovery ends without a batch. `testPartialPageBegunDuringRecoveryNeverCompletesTheNextBatch` sends all but the last byte of a page before confirmation and the last byte after START. The page is not archived, and the batch does not complete until the page arrives whole.
- **Contradictory storage gets no STOP.** A correlated mode-1 reply reporting oldest 20, newest 19 and 3 occupied slots, or pages 10–13 with 100 occupied slots, used to authorize recovery. `refusedPreflight` now also requires Keeper's existing `agreesWithOccupiedSlots`; there is no separate check. `testContradictoryStorageNeverAuthorizesARecoveryStop` covers forward, reversed, missing and wrapped bounds, and agreeing storage under the open, inclusive and empty readings.
- **A malformed fragment during recovery is never saved.** The invalid-fragment handler writes evidence only when `mayPersistBatchTraffic` allows it, which it never does during recovery (lines 1229–1239). The storage-freeing anomaly report is unchanged. Keeper keeps only a structural diagnostic, `recoveryInvalidFragment`, built by `StatusPayloadDump(fragment:)`. It keeps the header values (field 1 index, 2 sequence, 3 count) and, for every other field, only the field number, wire type and length: no payload bytes and no other scalar values (`testMalformedFragmentDiagnosticKeepsNoPayloadScalars`). `testMalformedFragmentDuringRecoveryWritesNothingToTheArchive` checks that the archive's files are unchanged in both recovery stages. With storage freeing installed it checks that nothing is written under `unverified`.

Mode 4 and any other unknown mode are described as "Pendant reported an unknown mode N." (code `unknownMode`), never as downloads on. Only modes 1–3 are download modes in the pinned proto (`BatchStopDiagnosis.downloadModes`).

**One rule for persisting radio traffic.** `SyncEngine.mayPersistBatchTraffic` (line 229) is the only test for whether anything that arrived on the radio may be written. It is true only when the current journaled batch's START write completed with a successful GATT write response: `KeeperBluetooth` reports that as `.wrote(.startBatch)` from `didWriteValueFor`, and a write error as `.failed`. `confirmStart` (line 1624) records it durably on the journal entry (`SyncRecord.startConfirmed`) before any page is persisted. Because it lives on the entry, a cleanup reconnect for a batch whose START was never confirmed keeps refusing after the attempt that wrote it has ended. Once a confirmed batch's entry completes, the rest of that attempt (its storage-freeing session) still counts as its traffic; a new batch, such as a storage-freeing follow-up, starts unconfirmed. Everything before a batch (preflight, recovery from downloads left on, a storage check with no batch) is refused. An earlier build ignores the new field; a record from an earlier build has none and is treated as unconfirmed.

**Traffic before the START write response.** ATT lets the Pendant's notifications arrive before the response to START, a write with response (Core 5.x, Vol 3, Part F, §3.3.2). Refusing them would drop legitimate pages, which would then be recorded as missing. Worse, if a follow-up observation dropped them, storage could be freed over a conflicting page Keeper never examined. So, from the moment START is submitted until its response, `receive` holds every completed message and malformed fragment, in order, in `earlyTraffic`. Nothing is examined or written while it is held.

**The limits count raw notifications.** A message that never completes stays in the radio's reassembler, where the engine never sees it: Codex sent 6,400 fragments (1,088,000 bytes in 32 unfinished messages) with START pending, and Keeper stayed `.receiving`. The radio now reports every GATT notification as `KeeperRadioEvent.notified(size)`, after the reassembler has taken it and before any message it completes (`KeeperBluetooth.didUpdateValueFor`; `FakeRadio.notify` does the same). While START is pending, the engine counts those raw notifications and bytes, and separately the held messages and their bytes. Either count over `SyncEngine.earlyTrafficLimit`, 1024 notifications or 512 KiB, ends the wait.

**The limits are memory limits.** They bound what Keeper holds unexamined while START's response is outstanding: partial and held messages are made of counted notifications, so together they stay under about 1 MiB. 512 KiB is 1024 notifications of 512 bytes, just under the 514-byte ATT maximum, so the byte limit binds only for oversized notifications. They are not a timing guarantee. ATT does not require the write response at any particular connection event; its only bound is the 30-second transaction timeout (Core 5.x, Vol 3, Part F, §3.3.3). The following figures are estimates, not measurements. A response usually follows within a connection event or two (15–30 ms intervals on iOS). The fastest link iOS offers, the 2M PHY with data length extension, carries at most about 175 kB/s, roughly 960 notifications per second at a 185-byte MTU or 720 at 247; at that ceiling 1024 notifications last about one second, and at a 30 ms interval with 4–6 notifications per event, 5–8 seconds. The Pendant's real notification rate, and so how often a real sync could reach these limits, has not been measured. Reaching them costs no recording: the batch stops and the pages stay on the Pendant for the next sync. (Earlier, 128 notifications at 170 bytes was only about 21 KiB, so the old "1 MiB" figure was misleading.)

- On overflow, the reassembler's partial messages and the held ones are both cleared, and the batch stops unconfirmed. The overflow consumes the notification that crossed the limit: the engine calls `KeeperRadio.consumeCurrentNotification()` while handling its `.notified`, and `KeeperBluetooth` and `FakeRadio` then deliver neither the message it completed nor its error. Before this, a malformed crossing notification also emitted `.invalidPayload`, which moved Keeper from `.stopping` to `.disconnecting` before OFF, scheduled a cleanup reconnect and locked storage freeing; a crossing fragment of a 65th group was refused by the reassembler's 64-group limit with the same effect, and a completed reply was logged as an unexamined reply. Keeper keeps nothing, sets `batchProblem` and `suppressStorageWork` so storage freeing will not use the batch, and says why (`SyncEngine.earlyTrafficOverflow`). Nothing is dropped silently, and no recording is lost: the pages stay on the Pendant for the next sync.
- A successful response is accepted only in `.receiving`, with the batch's journal entry active and the START response pending. `confirmStart` journals `startConfirmed` first, then replays the held events through the live path, in order: capture, the batch observation and its anomaly checks, and the reassembler's evidence rules all see them as if they had just arrived.
- Replay is tied to that confirmed batch and to the connection generation, and both are checked before every item. A held item is delivered only while the same confirmed batch is still receiving, or stopping, on the same connection; once the batch has left `.receiving`, the rest go to the stopping-phase handler, as live trailing traffic does. Once a disconnect begins or the batch ends, the rest is dropped. Codex's probe held three malformed fragments: the first stopped the batch, the second failed the stop and scheduled the cleanup reconnect, and the third re-entered `end()` and replaced that reconnect, leaving Keeper idle with `batchMayBeActive` set and no cleanup. The third is now dropped.
- `end()` never replaces or cancels a scheduled cleanup reconnect. While one is scheduled (`cleanupScheduled`, set only by `disconnect(then:cleanup:)` and cleared when the disconnect completes or times out), a second `end()`, from a replayed or live error during the disconnect, returns at once and leaves the reconnect and its disconnect timeout in place. The disconnect timeout's own fallback is unchanged.
- A write error, STOP (including the owner's Stop and background expiry), a disconnect or any other end discards the buffer unread. A response that arrives after that, in `.stopping` or later, is cleanup only: it never writes `startConfirmed` and never replays.
- STOP of a batch whose START is still unconfirmed also drops the partial messages, since none can belong to a usable batch. Otherwise 64 open groups would make the reassembler refuse the OFF status itself, which would lock storage freeing and abort the STOP.
- Every START, including a storage-freeing follow-up, first drops incomplete multipart messages (`discardPartialMessages`, after the journal entry and before the write), so a message begun before START never completes, and one whose fragments straddle the response is reassembled normally. The drop is not silent. `FragmentReassembler.discardUnfinished` reports each message dropped: its group, pieces received, byte count and the page indices its leading pieces name (`FlashPage.leadingPageIndices`, including a truncated last buffer). If anything was dropped at a START, that batch, or that follow-up observation, is disqualified: `batchProblem` and `suppressStorageWork` are set and the notice names the pages, so it opens no reservation, finishes no observation and cannot pass the trial. The dropped bytes never reach capture or the ledger, so they cover nothing in the archive; the batch's own delivery must bring each page whole. This fails closed: a dropped message can only block storage freeing, never allow it. Codex's two probes, a conflicting page 1 split across START and a redelivered page 5 split across the follow-up START, had produced a storage-free command through page 32 and a passed trial.

**No unfinished message at any storage-freeing decision.** Dropping at START catches only messages already open then; one begun later can still be open when Keeper decides. So storage freeing proceeds only while the reassembler holds no unfinished message (`KeeperRadio.unfinishedMessages`, read without changing anything) at each decision:

- at stop status, before the stopped observation is accepted (`batch.finish`, the reservation and `stoppedWitness`);
- in `finishSync`, before a follow-up observation is finished and so passes the trial;
- in the `validate` closure of `afterSync`, which `KeeperFreeing` runs synchronously immediately before `link.write(token)`, in the same step as the storage-free write.

An open message at any of these disqualifies that observation or reservation (`batchProblem`, `suppressStorageWork`), records why with the page indices it names, and nothing is sent. Fragments that arrive after the write is submitted are outside this rule; they are handled as quiescent deliveries or by the follow-up observation. Codex's probes for each: a conflicting page 1 begun after START was submitted and still open at OFF; a partial redelivery of page 5 that survived the follow-up's OFF; a partial first received after OFF, before the write.

**Disqualifying never silences anomalies.** `suppressStorageWork` means only that this attempt cannot be used for freeing. A separate flag, `anomalyReported`, set only by `storageAnomaly` and reset when an attempt begins, now gates the one-shot anomaly reports: a page outside the window, conflicting archived bytes, an unverified page. Before, a dropped partial set `suppressStorageWork`, and a redelivered page below the window in the same confirmed batch, with bytes identical to the archived copy, was never reported, so a qualified recorder stayed armed. An unfinished message by itself only disqualifies the attempt: it was never examined, and the next sync delivers the page again whole, where every check applies. When it names a page outside the window, the rule any delivered page gets, it is also reported as an anomaly, which locks storage freeing until a new trial: a redelivery of freed pages is evidence that the Pendant did not free what it confirmed. Locking for every dropped partial would be the stricter choice, but a partial left from a recovery STOP would then lock a qualified recorder after every downloads-on recovery, with nothing wrong.

| Persistence point | Gate |
|---|---|
| `capture`: `library.ingest` (raw pages, ledger, unverified evidence) and `library.preserve` for an incomplete notification | `guard mayPersistBatchTraffic` |
| `preserveUnexpected` for a malformed fragment | `if mayPersistBatchTraffic` |
| `preserveUnexpected` for a page the batch observation rejects or one outside the window, and that observation itself (`batch.receive`) | `if batch != nil, mayPersistBatchTraffic` |
| `quiescentDelivery`: `preserveUnexpected` of a delivery during `.freeing` | `if mayPersistBatchTraffic` |
| Stop status: `batch.finish`, `reserve` and `stoppedWitness` | `if let witness = batch, confirmed, …` |
| Stop status: selecting `.freeing` | `if confirmed, let reserved, reserved.failure == nil, !suppressStorageWork, stoppedWitness != nil` (line 1824); otherwise disconnect and end |
| Held early traffic (`earlyTraffic`) | not examined or written while held; replayed through the rows above only by `confirmStart`, after `startConfirmed` is journaled, each item only while the same confirmed batch is receiving or stopping on the same connection; discarded on a write error, STOP, disconnect or end |
| Early-traffic limits | raw notifications and bytes (`.notified`, before reassembly) and held messages, each against 1024 notifications and 512 KiB; overflow clears partial and held messages, stops the batch unconfirmed and disqualifies it |
| Unfinished messages dropped at START | reported by `discardUnfinished`; the batch or follow-up observation is disqualified (`batchProblem`, `suppressStorageWork`, notice naming the pages); an anomaly if a named page is outside the window; never captured |
| Unfinished messages at a storage-freeing decision | stop status, end of a follow-up observation, and the storage-free write (same synchronous step): any open message disqualifies, records why, and nothing is sent |
| The notification that overflows the limits | consumed: neither its message nor its error is delivered |
| One-shot anomaly reports (outside the window, conflicting bytes, unverified page) | gated by `anomalyReported`, never by `suppressStorageWork` |
| Cleanup reconnect scheduled by `end()` | a later `end()` returns without replacing or cancelling it |
| `confirmStart` (`store.confirmStart`, the journal write itself) | only in `.receiving`, with the batch's entry active and START's response pending |
| Stop status: the "Invalid matching stop status" anomaly | `batch != nil, mayPersistBatchTraffic` |
| `freeing.afterSync` and `link.finishObservation` | reached only through `stoppedWitness`, which is set only when confirmed |

Outside the rule: the provenance mark and the journal entry, written before START by design; the reservation that a storage check of an earlier storage-free request opens (the unchanged msg-7 reconciliation path, which persists no radio traffic itself; deliveries during it go through `quiescentDelivery`); and storage anomalies from malformed fragments and quiescent deliveries, which only lock storage freeing. `FakeRadio` delivers the START write response asynchronously, before the next event a test sends, and can deliver a write error or hold it (`.held` with `respondToStart`). Tests:

- the rule: `testAsyncStartWriteErrorPersistsNothingAfterIt` (also a malformed fragment after the error), `testFailedFollowUpStartWithAReservationPersistsNothing` (a thrown and an asynchronous write error), `testCleanupReconnectAfterAFailedStartKeepsRefusingPersistence`, and `testStartConfirmationIsDurableAndLegacyJournalsDecodeUnconfirmed`, which reloads the journal from disk and decodes a record without the key;
- the buffer: `testPageBeforeTheStartResponseIsHeldAndArchived`, `testEarlyConflictingPageIsReplayedAndBlocksStorageFreeing`, `testHeldFollowUpTrafficReachesTheObservationAndLocksStorageFreeing` (a redelivered page at or below `upTo`, an out-of-window page, a wrong-session page and a malformed envelope, each held in the follow-up observation, plus a control), `testEarlyTrafficOverflowStopsTheBatchAndKeepsNothing`, `testHeldTrafficIsDiscardedOnAStartWriteError` and `testPartialPageBeforeStartIsDiscardedAndOneAcrossTheResponseIsKept`;
- late responses: `testLateStartSuccessAfterStopIsCleanupOnly` and `testStartSuccessWhoseJournalWriteFailsPersistsNothing`;
- re-review: `testUnfinishedConflictSplitAcrossStartDisqualifiesTheBatch` and `testUnfinishedRedeliverySplitAcrossFollowUpStartFailsTheTrial` (Codex's two probes), `testReplayNeverCancelsTheScheduledCleanupReconnect` (two and three held fragments, and a live fragment during the disconnect), `testEarlyTrafficLimitsCountRawFragmentsAndCompletedMessages` (unfinished fragments of ATT size and of 1,000 bytes, completed notifications, and completed messages), and in Core `testDiscardUnfinishedReportsEachDroppedMessage`;
- third review: `testUnfinishedMessageAtStopStatusDisqualifiesTheBatch`, `testUnfinishedRedeliveryAtFollowUpOffFailsTheTrial` and `testUnfinishedMessageBeforeTheStorageFreeWriteSendsNothing` (Codex's three probes), `testUnfinishedMessageBeforeTheFollowUpPassesFailsTheTrial`, `testNotificationCrossingTheLimitIsConsumedAndTheStopCompletes` (a malformed fragment, a valid page, a 65th open group and a reply without status), `testStoppingAnUnconfirmedBatchClearsOpenGroupsSoOffIsRead` and `testDroppedPartialNeverSilencesAnAnomalyInTheConfirmedBatch`;
- against over-blocking: `testConfirmedBatchStillArchivesAndKeepsQuiescentEvidence` and `testConfirmedBatchKeepsMalformedFragmentEvidence`.

**Diagnostics never delay the radio.** Recording a refused reply updates the in-memory list at once. Encoding and the durable write of `Diagnostics/status-diagnostics.json` run on a separate serial queue, off the main actor. Entries recorded before that write starts share it, so the refused reply and up to five unexamined replies cost one write, after the STOP is sent. `SyncEngine.diagnosticsProblem` is a main-actor property, set at launch if the file cannot be loaded and updated when a write completes. On load, a valid file in the `Diagnostics` folder is authoritative; only when it is missing or damaged is the legacy file beside the journal read, and the first write carries its entries over. The legacy file is never deleted. Entries are trimmed to the newest 20 of each kind, and a notice's repeat count saturates at `Int.max`. The `Diagnostics` folder must be a real directory: it is checked without following links before any read, flag change or write, and otherwise `diagnosticsProblem` reports it at once. Diagnostics are best effort and never hold background time: only sync attempts take a background assertion, each with its real expiration handler. A write still queued when iOS suspends Keeper may be lost; the file is replaced atomically, so it keeps its earlier contents (`testRetryRightAfterAQueuedDiagnosticsWriteStillStopsOnExpiry`).

**Diagnostics can never break a journal write.** The journal's backup policy (`KeeperArchiveBackupPolicy.apply`) lists the support directory and then flags each entry. A durable write elsewhere could rename its `.pending-*` temporary in between, and the next lookup then threw "file not found". That could fail `foundDownloadsOn` (before the STOP), `batchRequested`, the gate clear after OFF, or the archive's backup migration. Two changes fix it:

- The scan now skips an entry only when the error itself is "not found" (Cocoa 4 or 260, POSIX `ENOENT`) and an `lstat` confirms the entry is gone. Every other error, such as a permission failure, a read-back failure or the symbolic-link refusal, propagates, and the Archive and Support exclusions are then never cleared (`testAnEntryThatStillExistsIsNeverSkippedWhateverTheError`).
- The diagnostics file moved into its own `Diagnostics` folder. Its temporaries never appear in the support directory, and preparing that folder flags only the folder: the writer never runs the support-directory or archive scan.

`BackupPolicyRaceTests` covers each direction with the real policy and an injected flag provider that renames a temporary mid-scan: a journal commit, a diagnostics write, and archive migration.

**Downgrade risk.** Builds before this branch cannot decode the new journal actions. Once `foundDownloadsOn`, `downloadsOnStopConfirmed` or `downloadsOnStopUnconfirmed` is written, an older build rejects the whole journal. It keeps a copy as `sync-journal-unreadable-<UUID>.json` and starts a new journal with a possibly active batch to stop, so the history and outstanding ranges drop out of view. Reinstalling the newer build does not restore them automatically. The README says not to install an older build after a recovery event.

The fix leaves several rules unchanged:

- `confirmsBatchStopped`;
- the journal-before-batch rule;
- the batch gate (`clearGate`);
- every ACK and storage-freeing gate.

STOP is the only new command use. It was already in the three-command allowlist (`KeeperRuntime.swift:6–13`).

**Pendant storage used** is now updated from every status reply that matches Keeper's request, in the preflight and in stop confirmation, including refused replies. The new `AutoSyncScheduler.State.storageObserved` records when, and the label reads "24% as of Dec 3, 11:40 PM".

## Root cause: what put the Pendant in batch mode

**No Keeper code path can start a batch without first writing a journal entry**:

- Every batch start goes through `SyncEngine.startBatch`. It writes the provenance mark, then `store.begin(record)` (line 1503), which appends `batchRequested`, before `send(.startBatch)` (line 1535).
- `startBatch` has two callers: the preflight completion (line 1441) and the storage-freeing follow-up observation (`observeFollowingBatch`, lines 1027–1028). Both go through the same function.
- The radio has no other path to the start command (`KeeperBluetooth.write`, line 250).

**Every exit from a running batch sends STOP or leaves the journal gate set for cleanup**. A disconnect or app kill, where STOP cannot be written, leaves `batchMayBeActive`, and launch or the next Sync now stops it first. The new `testEveryBatchExitSendsStop` and `testStorageFreeingLockDuringABatchStillStopsWithCorrelatedOff` cover these exits:

- radio failure;
- the owner's Stop;
- background expiry;
- loss of protected data;
- a malformed notification;
- a first-page timeout;
- a start write that throws after the journal entry;
- a StorageFreeingBatch lock.

The existing kill and relaunch tests cover the rest.

The owner's journal has no `batchRequested` after the completed sync of Dec 2 at 8:43:50 pm. That sync recorded `correlatedStopStatus`, a matching reply with downloads OFF. So, on this evidence:

- **No Keeper build put the Pendant into batch mode after Dec 2 at 8:43:50 pm**, including 1e49a56, 9f5298f and 87fdd41. Each would have journaled `batchRequested` first.
- **A reinstall or kill cannot leave Keeper's own batch running without a journal record**, because the record is durable before the command.
- **Something other than Keeper set mode 1.** Candidates are another BLE client of the same Pendant: the Limitless app (Keeper's idle hint already says to close it), Pendant Trial, Omi or pendant-cli. The firmware entering the mode on its own is also possible. The code cannot tell these apart.

Keeper's logs do not show which it was. To find out, check whether Limitless or Pendant Trial ran or connected on Dec 2–3, and whether Limitless shows lifelogs from those days.

Whatever the cause, Keeper now recovers once per attempt instead of deadlocking.

### The Dec 3 10:19:55 pm storage-freeing notice

This notice did not come from a live batch:

- **The text is saved, not live.** `StorageFreeingBatch.receive` (`PhoneStoragePolicy.swift:117`) produces "Unexpected page 2800364, session 270135". Keeper reports the rejection once per batch (`SyncEngine.swift:1245`) to `freeing.reportAnomaly`, which saves it as the coordinator's `state.message` (`StorageFreeingCoordinator.swift:186, 264`).
- **Each launch replays it.** On every launch, when storage freeing is installed, `installFreeing` re-reports a saved "locked" notice (`SyncEngine.swift:888`).
- **The diagnostics build records the replay with the current time.** Since f121cb0, while freeing is not in use, that report goes to `recordQuietStorageFreeing` (`SyncJournal.swift:609`), which stamps the entry with the current time.
- **The timestamp fits the first launch of the diagnostics build.** 87fdd41 was committed at 10:17:43 pm on Dec 3, and the entry is dated 10:19:55 pm, about two minutes later. No earlier build had a diagnostics file.

`testSavedLockIsReReportedAtLaunchWithoutAnyBatch` reproduces it: no radio command, no journal event, and the entry is dated at relaunch.

The saved text identifies the batch that caused the lock. It started at page 2800364, so it is the Dec 2 sync (window 2800364–2800372). That batch's first page belonged to session 270135, while the status's current session differed. `StorageFreeingBatch` requires every page to match the status's current session (`PhoneStoragePolicy.swift:114–118`; the scope comes from `window.session`, `SyncEngine.swift:1499`).

### Separate finding: storage freeing locks on ordinary syncs

The session rule above conflicts with recorded hardware behavior. In `keeper-real-page-sync.md`, no delivered page belonged to the status's current session; the pages came from earlier sessions. Any real batch whose oldest page is from an earlier session therefore locks storage freeing, so the first storage-free trial cannot pass on real data.

This branch does not change it, because the task forbids touching storage-freeing gates. It needs a design decision.

## Missing pages: oldest moved from 2800364 to 2801689 with no ACK

### Keeper sent no storage-free or ACK

- **Keeper's writes are limited to three commands.** They are status, batch start and batch stop (`KeeperRuntime.swift:6–13`). The stop command is `DownloadFlashPages{batch:false, realtime:false}`, which is not msg 7.
- **Freeing has one write path, and it needs a token.** The only storage-free write is `KeeperFreeingConnection.write` → `radio.writeStorageFree(token)` (`StorageFreeing.swift:274`). It requires an `AckBoundary.Token`.
- **The token cannot be created or encoded outside the coordinator.** `check-api.sh` verifies that the raw ACK encoder is uncallable, that the token has no public constructor, and that grants cannot be minted. A token comes only from `StorageFreeingCoordinator.perform`, after `planAfterSync`.
- **`planAfterSync` returned nothing on this phone, for two reasons:**
  - It throws for a rejected batch (`StorageFreeingCoordinator.swift:218`), and the Dec 2 batch was rejected (see above).
  - It returns nil unless the call is a supervised trial or `automaticEnabled`, which requires a qualified recorder (lines 98–99, 243). The trial never ran, and the lock clears qualification.
- **No freeing reservation was even opened.** After the lock, `suppressStorageWork` is set, so `confirmStop` never opens one (`SyncEngine.swift:1808`).
- **No write was left pending.** A pending storage-free intent would show as a reconciliation in Keeper, and none appeared.

### Batch mode and deletion in the docs

- **Batch downloads did not delete in the M3 trial.** In `m3-iphone-trial.md`, two batch downloads over separate connections returned the same 13 pages with identical hashes, including after a kill mid-batch. `keeper-real-page-sync.md` records the same: repeated batches redelivered identical pages.
- **Both reference implementations free pages explicitly.** In `pendant-plan.md` §2.2–2.3, both use msg 7 (`AcknowledgeProcessedData` / `DeleteFlashPage`). pendant-cli sends it right after each received page, and Omi's flows acknowledge automatically after saving. Neither treats transfer alone as deletion. §2.2 marks it unverified whether msg 7 erases or only marks pages free.
- **The proto defines no deletion in batch mode.** The pinned `server.proto` has no field or message suggesting that batch mode drops or overwrites pages. Only `DeleteFlashPage` (msg 7) frees storage.
- **The Pendant was not full.** Storage was about 24% used, so wrap-around overwriting is not indicated.

### Conclusion

Nothing in Keeper's code freed the roughly 1,325 pages, and the docs give no evidence that batch mode deletes on transfer. The local evidence does not explain the advance.

One explanation fits both observations, the stuck batch mode and the advanced oldest page: another host ran a batch download and then sent msg 7. The official Limitless app does both. This is unverified.

A firmware behavior not covered by the docs remains possible. Either way, the pages are not recoverable from the Pendant. If an official app uploaded them, its account may still hold them.

## Not verified here

- Real hardware: the Pendant's response to STOP while another host has set mode 1, 2 or 3; whether mode 3 (Wi-Fi) honors `DownloadFlashPages{false,false}`.
- What set mode 1 on the owner's Pendant.
