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

then `SyncEngine.refusedPreflight` (`SyncEngine.swift:1706`) does the following:

1. It writes `foundDownloadsOn` to the journal, durably, before any command (`SyncJournalStore.recordDownloadsOnRecovery`, refused while a batch is journaled).
2. It sends the existing `stopBatch` command as the attempt's one recovery STOP (`downloadsOnStopUsed`, set at line 1514 and reset only when the attempt ends at line 2118).
3. On the STOP write, it sends a new status request (line 1382). Only a reply to that request that passes the unchanged `confirmsBatchStopped` continues. Keeper records `downloadsOnStopConfirmed` and runs the ordinary preflight and batch, which writes its own `batchRequested` before START. Recovery stays in effect until then: right after the durable `batchRequested` entry, `startBatch` drops every incomplete multipart message on the connection (`KeeperRadio.discardPartialMessages`, line 1551) and ends recovery, before any radio event can arrive. Nothing is persisted until the Pendant acknowledges the START write (see **One rule for persisting radio traffic** below).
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
- **A malformed fragment during recovery is never saved.** The invalid-fragment handler writes evidence only when `mayPersistBatchTraffic` allows it, which it never does during recovery (lines 1262–1277). The storage-freeing anomaly report is unchanged. Keeper keeps only a structural diagnostic, `recoveryInvalidFragment`, built by `StatusPayloadDump(fragment:)`. It keeps the header values (field 1 index, 2 sequence, 3 count) and, for every other field, only the field number, wire type and length: no payload bytes and no other scalar values (`testMalformedFragmentDiagnosticKeepsNoPayloadScalars`). `testMalformedFragmentDuringRecoveryWritesNothingToTheArchive` checks that the archive's files are unchanged in both recovery stages. With storage freeing installed it checks that nothing is written under `unverified`.

Mode 4 and any other unknown mode are described as "Pendant reported an unknown mode N." (code `unknownMode`), never as downloads on. Only modes 1–3 are download modes in the pinned proto (`BatchStopDiagnosis.downloadModes`).

**One rule for persisting radio traffic.** `SyncEngine.mayPersistBatchTraffic` (line 233) is the only test for whether anything that arrived on the radio may be written. It is true only when the current journaled batch's START write completed with a successful GATT write response: `KeeperBluetooth` reports that as `.wrote(.startBatch)` from `didWriteValueFor`, and a write error as `.failed`. `confirmStart` (line 1666) records it durably on the journal entry (`SyncRecord.startConfirmed`) before any page is persisted. Because it lives on the entry, a cleanup reconnect for a batch whose START was never confirmed keeps refusing after the attempt that wrote it has ended. Once a confirmed batch's entry completes, the rest of that attempt (its storage-freeing session) still counts as its traffic; a new batch, such as a storage-freeing follow-up, starts unconfirmed. Everything before a batch (preflight, recovery from downloads left on, a storage check with no batch) is refused. An earlier build ignores the new field; a record from an earlier build has none and is treated as unconfirmed.

**Traffic before the START write response.** ATT lets the Pendant's notifications arrive before the response to START, a write with response (Core 5.x, Vol 3, Part F, §3.3.2). Refusing them would drop legitimate pages, which would then be recorded as missing. Worse, if a follow-up observation dropped them, storage could be freed over a conflicting page Keeper never examined. So, from the moment START is submitted until its response, `receive` holds every completed message and malformed fragment, in order, in `earlyTraffic`. Nothing is examined or written while it is held.

**The limits count raw notifications.** A message that never completes stays in the radio's reassembler, where the engine never sees it: Codex sent 6,400 fragments (1,088,000 bytes in 32 unfinished messages) with START pending, and Keeper stayed `.receiving`. The radio now reports every GATT notification as `KeeperRadioEvent.notified(size)`, before the reassembler sees it and so before any message it completes (`KeeperBluetooth.didUpdateValueFor`; `FakeRadio.notify` does the same). While START is pending, the engine counts those raw notifications and bytes, and separately the held messages and their bytes. Either count over `SyncEngine.earlyTrafficLimit`, 1024 notifications or 512 KiB, ends the wait.

**The limits are memory limits.** They bound what Keeper holds unexamined while START's response is outstanding: partial and held messages are made of counted notifications, so together they stay under about 1 MiB. 512 KiB is 1024 notifications of 512 bytes, just under the 514-byte ATT maximum, so the byte limit binds only for oversized notifications. They are not a timing guarantee. ATT does not require the write response at any particular connection event; its only bound is the 30-second transaction timeout (Core 5.x, Vol 3, Part F, §3.3.3). The following figures are estimates, not measurements. A response usually follows within a connection event or two (15–30 ms intervals on iOS). The fastest link iOS offers, the 2M PHY with data length extension, carries at most about 175 kB/s, roughly 960 notifications per second at a 185-byte MTU or 720 at 247; at that ceiling 1024 notifications last about one second, and at a 30 ms interval with 4–6 notifications per event, 5–8 seconds. The Pendant's real notification rate, and so how often a real sync could reach these limits, has not been measured. Reaching them costs no recording: the batch stops and the pages stay on the Pendant for the next sync. (Earlier, 128 notifications at 170 bytes was only about 21 KiB, so the old "1 MiB" figure was misleading.)

- On overflow, the reassembler's partial messages and the held ones are both cleared, and the batch stops unconfirmed. The overflow consumes the notification that crossed the limit: the engine calls `KeeperRadio.consumeCurrentNotification()` while handling its `.notified`, and since `.notified` comes first, the reassembler never sees that notification. It cannot complete or poison a group that was open before it, so the overflow drops and reports that group (Gemini's fifth-review probe: a 1,025th notification that would complete, or poison, an open group). Before this, a malformed crossing notification also emitted `.invalidPayload`, which moved Keeper from `.stopping` to `.disconnecting` before OFF and scheduled a cleanup reconnect; a crossing fragment of a 65th group was refused by the reassembler's 64-group limit with the same effect, and a completed reply was logged as an unexamined reply. Keeper keeps nothing, sets `batchProblem` and `suppressStorageWork`, and says why (`SyncEngine.earlyTrafficOverflow`). Everything the overflow drops (partial messages, held messages and errors, and the crossing notification) was never examined, so every overflow is a storage anomaly under the fragment rule below and locks storage freeing. No recording is lost: the pages stay on the Pendant for the next sync.
- A successful response is accepted only in `.receiving`, with the batch's journal entry active and the START response pending. `confirmStart` journals `startConfirmed` first, then replays the held events through the live path, in order: capture, the batch observation and its anomaly checks, and the reassembler's evidence rules all see them as if they had just arrived.
- Replay is tied to that confirmed batch and to the connection generation, and both are checked before every item. A held item is delivered only while the same confirmed batch is still receiving, or stopping, on the same connection; once the batch has left `.receiving`, the rest go to the stopping-phase handler, as live trailing traffic does. Once a disconnect begins or the batch ends, the rest is dropped. Codex's probe held three malformed fragments: the first stopped the batch, the second failed the stop and scheduled the cleanup reconnect, and the third re-entered `end()` and replaced that reconnect, leaving Keeper idle with `batchMayBeActive` set and no cleanup. The third is now dropped.
- `end()` never replaces or cancels a scheduled cleanup reconnect. While one is scheduled (`cleanupScheduled`, set only by `disconnect(then:cleanup:)` and cleared when the disconnect completes or times out), a second `end()`, from a replayed or live error during the disconnect, returns at once and leaves the reconnect and its disconnect timeout in place. The disconnect timeout's own fallback is unchanged.
- A write error, STOP (including the owner's Stop, a timeout and background expiry), a disconnect or any other end discards the buffer unread. **A START that was submitted but never confirmed is a storage anomaly and locks storage freeing, whatever the buffers held** (`abandonUnconfirmedStart`). The Pendant may have sent, and Keeper may have completed and discarded, any page before the batch was abandoned, even when nothing is held or open at the end. Codex's fifth-review blocker held a conflicting page 33 (complete, or dropped by the reassembler on a conflicting duplicate piece), and the sixth-review probe let the same page arrive in two fragments during `.stopping`, complete normally and be discarded, with nothing open at OFF. Both had kept qualification, and the next sync wrote through page 36. OFF still completes normally. Traffic that reaches an unconfirmed batch during `.stopping` also locks; that only backs up the lock at STOP. A held fragment error (`.invalidPayload`) is reported once, when it arrives, as it is on `main`; its replay keeps only the evidence and the attempt's failure, so nothing is persisted before then and only one review record is written. Items left unreplayed when a replay stops are reported too, for example after the STOP write fails once the held pages complete the window. A response that arrives after that, in `.stopping` or later, is cleanup only: it never writes `startConfirmed` and never replays.
- The rule also holds across process death, through the unverified-batch hold below.
- STOP of a batch whose START is still unconfirmed also drops the partial messages, since none can belong to a usable batch. Otherwise 64 open groups would make the reassembler refuse the OFF status itself and abort the STOP. Each dropped message is a storage anomaly under the fragment rule below.
- Every START, including a storage-freeing follow-up, first drops incomplete multipart messages (`discardPartialMessages`, after the journal entry and before the write), so a message begun before START never completes, and one whose fragments straddle the response is reassembled normally. The drop is not silent. `FragmentReassembler.discardUnfinished` reports each message dropped, structurally only: its group, pieces received and byte count. Anything dropped at a START is a storage anomaly under the fragment rule below. The dropped bytes never reach capture or the ledger, so they cover nothing in the archive; the batch's own delivery must bring each page whole. Codex's two probes, a conflicting page 1 split across START and a redelivered page 5 split across the follow-up START, had produced a storage-free command through page 32 and a passed trial.

**The unverified-batch hold.** Codex found a new process-death ordering in each round, so one durable rule replaces the per-path checks: a batch whose early traffic has not been examined is *held* in the sync journal, and a held record locks storage freeing before anything clears its gate or retires it, in any process.

- **Set** by `SyncJournalStore.begin`, the durable `batchRequested` entry written before the START write: `SyncRecord.verified` is absent, so the record is held. A record from an earlier build has no such field and is held too.
- **Released** (`verified = true`) only in-process, in three cases:
  - `confirmStart`, in the same journal write as `startConfirmed`, when nothing arrived before the START response, no multipart message was unfinished and no anomaly had been reported;
  - otherwise only after durable archive success (`verifyHeld`, eighth review). The release waits until every held message has been replayed and every multipart message that was unfinished at confirmation has completed (the reassembler groups recorded then; a message begun after START does not count). It is then queued once, on the connection that confirmed START, behind the archive work those messages started. It is never released if anything failed meanwhile: a capture the archive could not save (a write error, the archive unavailable), a capture that could not be passed to the archive at all, any storage anomaly, held messages left unreplayed, or, while the gate is still set, a lost link or the attempt ending. Each marks the pending release failed for good; the hold then stays and is settled as a lock. `begin` drops any pending release, so a cleanup's reset anomaly flags cannot release it;
  - when no START was submitted, the START write threw or background time ran out between the journal entry and the write, and no anomaly is known in the attempt.
- **Never released** by OFF, the gate clear, cleanup or retirement.
- **Settled** (`settleHold`) before the gate clears and before the record retires (`commit`), and when the journal is loaded at every launch (`reloadJournal`, which runs in `init`, before any coordinator exists). A record still held, and not this process's own queued release (honoured only at the gate clear, never at retirement), is locked in two steps:
  1. One journal write records both `holdLocked` on the record and the deferred lock `SyncJournal.storageLockPending`.
  2. The lock is enforced: the coordinator records it (a review record, permit revoked), and only then is `storageLockPending` removed. With no coordinator, the owner permit is removed through Core's `revokePermit(in:)`, which needs no open archive (`SyncEngine.live` injects it for a cold launch), and the deferred lock stays for the coordinator installed next. `installFreeing` records it before anything reads the coordinator's state.
  The gate guards capture and ACK; the lock guards storage freeing (Codex's ninth-review finding 1). So the gate clear and retirement need the lock to be *durable*, not applied: step 1's journal write is enough. If enforcement fails (the coordinator cannot record it and the permit cannot be removed), the lock stays pending in the journal and storage freeing stays blocked (`storageLockOutstanding`: no trial, no reservation, no reconciliation) until a coordinator records it, while ordinary sync goes on as on `main`. A storage-free request waiting for its reconciliation does not change that (Codex's tenth-review finding 1): while the lock blocks the check, Sync now and automatic wakes run an ordinary capture, and the request is kept for when the lock is recorded.
  Each deferred lock carries an incident ID in the journal (`storageLockIncident`; a hold's lock uses its record's ID, so the same hold found again at every Retry is one incident). The coordinator names the review record after it and writes nothing for an incident it already recorded, so when removing the lock from the journal fails, only that removal is retried, and its failure is shown like any other journal write's (Codex's tenth-review finding 2). `settleHold` throws, leaving the gate and the record as they are, only when the lock cannot be made durable: when step 1's write fails, or when a lock held only in memory can be neither recorded, written to the journal nor enforced by removing the permit. Only the gate clear of a batch this attempt confirmed (`.stopping`, never a cleanup's `.stoppingInterrupted`) may wait for this process's own pending release, and only once that release is queued behind its archive work; one still awaiting an unfinished message is locked like any other (Gemini's ninth-review Low 1). Retirement never waits.
- **A record confirmed OFF that cannot be retired blocks syncing**, as an unreadable journal does on `main` (Codex's eighth-review finding 2). `reloadJournal` keeps `journalProblem` set, so Retry stays shown and nothing searches. `begin` refuses the attempt before discovery: it releases the background time, completes a pending refresh as failed and lets automatic sync back off. Retirement is retried on Retry, at the next launch and when a coordinator is installed; once it succeeds, the launch it held back continues. A failure notice from the deferred lock or the retirement is not replaced by the coordinator's own notice.
- **Every process death leaves a locked state.** At each point a death leaves one of:
  - a held record not yet locked: the next launch locks it;
  - a written deferred lock: enforced at launch and recorded by the next coordinator;
  - a coordinator that has already recorded the lock;
  - a record released by a clean replay.
  A second or third death changes none of this, because nothing removes a written lock except the coordinator's own durable record.
- `storageAnomaly` with no coordinator also writes the deferred lock and revokes the permit, so a lock raised before the archive opens is no longer lost on unlock. If the journal write fails, the permit is still revoked, on its own. If that fails too, the lock is kept in memory, storage freeing stays blocked, and it is made durable before any gate clears or record retires; until then neither happens. Every enforcement drains it first, so a coordinator installed later records it even with no gate clear or retirement in between (Gemini's ninth-review Low 2).
- A permit entry that is not a regular file (a directory, a symbolic link) is never deleted: Core renames it aside in the same directory, as `owner-trial.permit.quarantine-<uuid>`, and syncs the directory. No coordinator opens over such an entry, as on `main` (Gemini's tenth-review P2 reverted an attempt to open one locked, which let a recovery trial save a storage request it could never send): ordinary sync goes on, and no trial can start until the entry is set aside. If even the rename fails, the lock stays pending as above.
- A journal that can be read at launch but not written (a full disk, Codex's ninth-review finding 2) is not an unreadable journal. If the hold's lock cannot be written, it is kept in memory and the permit revoked; the validated record still drives the cleanup STOP at launch and on an explicit cleanup, as on `main`. The gate stays set until the lock can be saved.
- The correlated, control-only OFF reply that a STOP asks for (`StorageFreeingStatus.isControlEnvelope` and the unchanged `confirmsBatchStopped`) is exempt from the late-traffic lock. A START that was never submitted therefore keeps qualification, as on `main` (Codex's seventh-review finding 3), while a page arriving during that STOP still locks.

Crash-point sweep. The test journal store copies the whole data directory after every durable journal write. Each copy is exactly what a process death right after that write leaves on disk, and each is relaunched. For one notification carrying two versions of page 33, held before the START response, the batch's journal writes are:

| Write | Journal state after it |
|---|---|
| 1 | gate set, START unconfirmed, held (`begin`) |
| 2 | gate set, START confirmed, held (`confirmStart`; Codex's finding 1) |
| 3 | held, lock written, lock pending (`lockHold` before the gate clear) |
| 4 | held, lock written (`clearStorageLock` after the coordinator's record) |
| 5 | gate cleared, held, lock written (`clearGate`) |
| 6 | retired |

Every relaunch ends with the permit revoked, the lock recorded, no pending lock and no storage-free command past page 32. That holds after a second death at each of the relaunch's own journal writes, and after a third launch, which covers Codex's finding 2: a death before confirmation, then one right after the relaunch's gate clear. It also holds for a cold relaunch with no archive and the archive opening held, with a working permit revoker and with one that throws (Gemini's seventh-review findings 1 and 2). Since the ninth review, the throwing revoker no longer holds back the gate or retirement: the lock stays pending, with no storage-freeing trial, until the coordinator records it.

Tenth review, two more sweeps, each ending with no storage-free command past page 32:
- every journal write of a supervised trial that wrote through page 32, relaunched with a coordinator that opens but can never record a lock. Every point retires its record; where a lock is pending, Sync now is still an ordinary capture that completes, and a pending storage request is kept;
- every crash point of the conflicting batch with the sync journal unwritable, retried four times. Each lock is recorded at most once, and no second record follows once writes work again; every point then ends locked.

Ninth review, two more relaunch sweeps over every crash point of the conflicting batch, each ending locked with no storage-free command past page 32:
- a damaged permit (a directory holding a file), once set aside by the revoker, and once with every revocation failing and no coordinator able to open. Cleanup always finishes and clears the gate; the directory's contents are kept;
- every journal write failing at relaunch. A gated record still gets its cleanup STOP and keeps its gate; a stopped record waits behind Retry. Once writes work again, each point retires and ends locked.

The same sweep over a clean batch, a held page identical to the archived one, has five writes:
1. held (`begin`);
2. confirmed, held;
3. released (the queued release after the replay);
4. gate cleared;
5. retired.

A death at writes 1 or 2 locks, because nothing then proves what arrived. A death at writes 3–5 keeps qualification, and the next sync frees as before.

Eighth review, the archive-failure sweeps. The same held clean page 33, with one fault injected, is run in-process and relaunched from every journal write. The release never happens, the process locks when the gate clears, and every relaunch ends locked with no storage-free command past page 32:
- the archive cannot save the replayed page as START is confirmed (the capture fails during the replay);
- its archive write fails after confirmation, while the result is still pending behind the release;
- the link is lost before the results land, with the archive results first, with the cleanup first, and after an anomaly.

A multipart message begun before the START response and unfinished at confirmation keeps the hold until it completes and is archived: a death before then locks, and one after keeps qualification.

**Unresolved fragments lock storage freeing.** On any attempt that could lead to storage freeing, a message the reassembler held that did not complete through the normal path is a storage anomaly: `storageAnomaly()` runs, and storage freeing locks until a new trial. That covers a message dropped at START, at STOP of an unconfirmed batch, at the early-traffic limit, when the attempt ends (`end()`, including after a disconnect) or when the link closes; a message still open at any storage-freeing decision; held early traffic abandoned unread; any START submitted but never confirmed, whatever was held, including one found interrupted by cleanup after a relaunch; and every fragment the reassembler refuses (`.invalidPayload`). The reassembler drops a group by itself only on a conflicting piece (a different count, or a different payload for a piece it already has; `Wire.swift:175–181`), which also poisons the group's ID. Its other refusals (a 65th group, the 4 MiB size limit, a poisoned ID) refuse only that fragment. Every one of these reaches the engine as `.invalidPayload`, which sets `sawUnresolvedFragment` and reports a storage anomaly. Nothing in an unfinished message is parsed, and Keeper does not ask whether it lies inside the window. An unfinished envelope can hold a whole page, even a conflicting one inside the window (Codex's round 4 probe 1). Earlier rounds parsed the leading pieces for page indices (`FlashPage.leadingPageIndices`, now removed) and locked only when a named page lay outside the window. That parser missed a page 0 whose default index was omitted (probe 4), and it never saw an in-window conflict.

- One attempt-scoped flag, `SyncEngine.sawUnresolvedFragment`, is set the moment a message is dropped or found open, together with the anomaly. It is reset when an attempt begins.
- The report is never skipped because `suppressStorageWork` or `anomalyReported` is already set: a disqualified attempt still locks (probe 2). Reporting again is harmless; each report locks again and writes its own review record.
- `KeeperRadio.discardPartialMessages()` and `unfinishedMessages` include messages the radio dropped itself when a link closed or a new connection began (`KeeperBluetooth.resetAssembler`), until the engine is told of them. `end()` drops and reports whatever is open or kept, before anything else, even on a repeated `end()`.
- Every commit point checks the flag and the live reassembler (`fragmentsResolved(at:)`) in the same synchronous step as the commit:
  - at stop status, first, before any other condition, so neither an earlier disqualification nor freeing being unavailable (a locked iPhone) skips it;
  - in Core's commit (`StorageFreeingCoordinator.settle`, the `confirm` closure): after the follow-up observation's continuation has resumed and immediately before the trial's qualification is recorded, and immediately before a confirmed automatic write is recorded, in `perform` and in `reconcile`. Refused there, the outcome is recorded unconfirmed and storage freeing locks (probe 3);
  - before the storage-free write (Core's `eligible` closure). Core runs it with the fresh pre-write status before it saves the pending intent, in the same synchronous step as the write. Refused there, nothing was submitted and nothing is left pending, so the next sync is an ordinary one, not a reconciliation (probe 5). A failure after the intent is saved, where the write could have been submitted, keeps the pending reconciliation as before.
- The `.freeing` intervals are covered the same way: a message open during a post-write status read is caught at Core's commit; one open when the interval ends without a plan, or before the `.freeing` disconnect, is dropped and reported by `end()`.

The cost is accepted: a qualified recorder locks after a downloads-on recovery, because the recovery STOP usually leaves partial messages behind, and the owner must run the trial again. Storage freeing is off in the shipped app and paused pending a redesign (PR #9), so this costs nothing today, and the simpler rule leaves no parsing to get wrong. Every leftover partial now locks storage freeing; there is no longer a path that only disqualifies an attempt.

| Persistence point | Gate |
|---|---|
| `capture`: `library.ingest` (raw pages, ledger, unverified evidence) and `library.preserve` for an incomplete notification | `guard mayPersistBatchTraffic` |
| `preserveUnexpected` for a malformed fragment | `if mayPersistBatchTraffic` |
| `preserveUnexpected` for a page the batch observation rejects or one outside the window, and that observation itself (`batch.receive`) | `if batch != nil, mayPersistBatchTraffic` |
| `quiescentDelivery`: `preserveUnexpected` of a delivery during `.freeing` | `if mayPersistBatchTraffic` |
| Stop status: `batch.finish`, `reserve` and `stoppedWitness` | `if let witness = batch, confirmed, resolved, …`, with `resolved` computed first |
| Stop status: selecting `.freeing` | `if confirmed, resolved, let reserved, reserved.failure == nil, !suppressStorageWork, stoppedWitness != nil`; otherwise disconnect and end |
| Held early traffic (`earlyTraffic`) | not examined or written while held, but a held fragment error is reported as a storage anomaly on arrival, once (its replay does not report it again); replayed through the rows above only by `confirmStart`, after `startConfirmed` is journaled, each item only while the same confirmed batch is receiving or stopping on the same connection; discarded on a write error, STOP, disconnect or end; an unreplayed remainder is a storage anomaly |
| A START submitted but never confirmed | a storage anomaly at STOP (cancel, timeout, background expiry, START write error) or at the end of the attempt (disconnect), whatever the buffers held; traffic reaching the unconfirmed batch during `.stopping` also locks; OFF completes normally |
| Clearing a gate or retiring a record (in-process, a later connection, or at launch) | `settleHold` first: a held record writes `holdLocked` and the deferred lock in one write, then the coordinator records it or the permit is revoked. If neither works, the lock stays pending and storage freeing blocked, but the gate clears. It throws, and nothing is cleared or retired, only when the lock cannot be made durable |
| The journal's deferred lock (`storageLockPending`) | enforced at every launch; recorded by the next coordinator before its state is read; removed only after that record |
| Releasing the hold after held traffic or an unfinished message (`verifyHeld`) | only after every replayed or completed early message's archive result, on the connection that confirmed START, with no archive failure, skipped capture, anomaly, unreplayed message, or (while gated) lost link or ended attempt |
| A stopped record that cannot be retired | `journalProblem` and Retry; no discovery, sync or reconciliation (`begin`) until it retires |
| An anomaly with no coordinator whose deferred lock cannot be written | the permit is revoked on its own; if that fails too, kept in memory, blocking storage freeing, and made durable by `settleHold` before any gate clears or record retires |
| A permit entry that is not a regular file | renamed aside as `owner-trial.permit.quarantine-<uuid>`, never deleted; if the rename fails, the lock stays pending and ordinary sync continues with storage freeing blocked |
| The hold's lock cannot be written at launch (the journal reads) | kept in memory, permit revoked; cleanup STOP still sent; the gate stays until the lock is saved |
| A lock pending while a storage-free request awaits reconciliation | Sync now and automatic wakes run an ordinary capture; the request is kept; no trial, reservation or reconciliation until the lock is recorded |
| The coordinator recorded a lock but the journal cannot drop it | recorded once under its incident ID; only the journal update is retried, and its failure is shown |
| A correlated, control-only OFF reply during the STOP of an unconfirmed batch | exempt from the late-traffic lock; any other traffic locks |
| Early-traffic limits | raw notifications and bytes (`.notified`, before reassembly) and held messages, each against 1024 notifications and 512 KiB; overflow clears partial and held messages, stops the batch unconfirmed and locks storage freeing |
| Unfinished messages dropped (START, STOP of an unconfirmed batch, overflow, `end()`, a closed link) | a storage anomaly: locks storage freeing until a new trial and sets `sawUnresolvedFragment`; never parsed, never captured |
| Unfinished messages at a storage-freeing commit | `fragmentsResolved(at:)`, in the same synchronous step as: the stop status (first), Core's `eligible` before the pending intent, and Core's `confirm` before a trial passes or a write is recorded as confirmed; an open message or the flag refuses and locks |
| The notification that overflows the limits | consumed before the reassembler sees it: no message, error or group change |
| One-shot anomaly reports (outside the window, conflicting bytes, unverified page) | gated by `anomalyReported`, never by `suppressStorageWork` |
| Cleanup reconnect scheduled by `end()` | a later `end()` returns without replacing or cancelling it |
| `confirmStart` (`store.confirmStart`, the journal write itself) | only in `.receiving`, with the batch's entry active and START's response pending |
| Stop status: the "Invalid matching stop status" anomaly | `batch != nil`, confirmed or not (it persists no radio bytes); it fails only a confirmed follow-up observation (`reserved?.observing == true, mayPersistBatchTraffic`), so an unconfirmed STOP still finishes to OFF |
| `freeing.afterSync` and `link.finishObservation` | reached only through `stoppedWitness`, which is set only when confirmed |

Outside the rule: the provenance mark and the journal entry, written before START by design; the reservation that a storage check of an earlier storage-free request opens (the unchanged msg-7 reconciliation path, which persists no radio traffic itself; deliveries during it go through `quiescentDelivery`); and storage anomalies from malformed fragments and quiescent deliveries, which only lock storage freeing. `FakeRadio` delivers the START write response asynchronously, before the next event a test sends, and can deliver a write error or hold it (`.held` with `respondToStart`). Tests:

- the rule: `testAsyncStartWriteErrorPersistsNothingAfterIt` (also a malformed fragment after the error), `testFailedFollowUpStartWithAReservationPersistsNothing` (a thrown and an asynchronous write error), `testCleanupReconnectAfterAFailedStartKeepsRefusingPersistence`, and `testStartConfirmationIsDurableAndLegacyJournalsDecodeUnconfirmed`, which reloads the journal from disk and decodes a record without the key;
- the buffer: `testPageBeforeTheStartResponseIsHeldAndArchived`, `testEarlyConflictingPageIsReplayedAndBlocksStorageFreeing`, `testHeldFollowUpTrafficReachesTheObservationAndLocksStorageFreeing` (a redelivered page at or below `upTo`, an out-of-window page, a wrong-session page and a malformed envelope, each held in the follow-up observation, plus a control), `testEarlyTrafficOverflowStopsTheBatchAndKeepsNothing`, `testHeldTrafficIsDiscardedOnAStartWriteError` and `testPartialPageBeforeStartIsDiscardedAndOneAcrossTheResponseIsKept`;
- late responses: `testLateStartSuccessAfterStopIsCleanupOnly` and `testStartSuccessWhoseJournalWriteFailsPersistsNothing`;
- re-review: `testUnfinishedConflictSplitAcrossStartDisqualifiesTheBatch` and `testUnfinishedRedeliverySplitAcrossFollowUpStartFailsTheTrial` (Codex's two probes), `testReplayNeverCancelsTheScheduledCleanupReconnect` (two and three held fragments, and a live fragment during the disconnect), `testEarlyTrafficLimitsCountRawFragmentsAndCompletedMessages` (unfinished fragments of ATT size and of 1,000 bytes, completed notifications, and completed messages), and in Core `testDiscardUnfinishedReportsEachDroppedMessage`;
- third review: `testUnfinishedMessageAtStopStatusDisqualifiesTheBatch`, `testUnfinishedRedeliveryAtFollowUpOffFailsTheTrial` and `testUnfinishedMessageBeforeTheStorageFreeWriteSendsNothing` (Codex's three probes), `testUnfinishedMessageBeforeTheFollowUpPassesFailsTheTrial`, `testNotificationCrossingTheLimitIsConsumedAndTheStopCompletes` (a malformed fragment, a valid page, a 65th open group and a reply without status), `testStoppingAnUnconfirmedBatchClearsOpenGroupsSoOffIsRead` and `testDroppedPartialNeverSilencesAnAnomalyInTheConfirmedBatch`;
- fourth review: `testWholeConflictingPageInAnUnfinishedEnvelopeLocks`, `testOpenGroupAtOffLocksAfterAnEarlierDisqualificationOrWhileLocked`, `testRefusedWriteLeavesNoPendingIntent`, `testMessageOpenedAfterTheObservationReturnsFailsTheTrial`, `testOpenMessageAtTheConfirmedPostWriteStatusRecordsNoConfirmation` and `testImplicitPageZeroInAnUnfinishedEnvelopeLocks` (Codex's six probes), `testMessageOpenWhenAFreeingIntervalWithoutAPlanEndsLocks` and `testMessageOpenWhenTheLinkDropsLocks`, and in Core `testRefusalBeforeTheIntentLeavesNothingPending` and `testRefusalAtTheCommitPassesNoTrialAndConfirmsNoWrite`;
- fifth review: `testUnexaminedEarlyTrafficAbandonedBeforeStartIsConfirmedLocks` (a group the reassembler dropped, a malformed fragment and a held page, each with a START write error, the owner's stop and a disconnect), `testHeldItemsLeftUnreplayedLock`, `testCrossingNotificationNeverCompletesOrPoisonsAnOpenGroup`, `testMessageOpenWhenAPendingWriteReconcilesLocks`, and in Core `testRefusalAtTheCommitAlsoAppliesToReconciliation`;
- sixth review: `testUnconfirmedStartLocksWhateverTheBuffersHeld` (nothing held, and a conflicting page completed in two fragments during `.stopping`, each with the owner's stop, a START write error, background expiry and a disconnect; Codex 1 and Gemini 1), `testHeldMalformedFragmentIsReportedOnce` (Codex 3), `testInvalidMatchingStopStatusOfAnUnconfirmedBatchLocks` and `testInvalidMatchingStopStatusOfAnUnconfirmedFollowUpStillFinishesToOff` (Gemini detail 1), and in Core `testRevokingThePermitWithoutACoordinatorRequiresANewTrial`;
- seventh review: `testCrashSweepOverAConflictingHeldPageAlwaysEndsLocked` (Codex 1 and 2, two levels of crash points), `testColdRelaunchFromEveryCrashPointLocksBeforeTheArchiveOpens` (Gemini 1, 2 and 5: no archive at launch, a working and a throwing permit revoker), `testCrashSweepOverACleanBatchKeepsQualificationOnceReleased`, `testStartWriteThatThrowsKeepsQualificationThroughTheOffReply` (Codex 3, Gemini 4), `testHoldWaitsForTheReplayedPagesArchiveResults` (the hold outlives `confirmStart` until the replayed pages' archive results are in), `testAnomalyBeforeTheArchiveOpensIsRecordedByTheNextCoordinator` (the deferred lock: an anomaly with no coordinator revokes the permit at once and is recorded once the archive opens), and `testProcessDeathBeforeStartConfirmationLocksAtRelaunch` (replacing the sixth review's cleanup test); `testUnconfirmedStartLocksWhateverTheBuffersHeld` now includes the first-page timeout;
- eighth review: `testArchiveUnavailableBeforeStartConfirmationKeepsTheHold` and `testArchiveWriteErrorOnAReplayedPageKeepsTheHold` (Codex 1 and Gemini's capture failure), `testLinkLostBeforeTheReplayedResultsLandKeepsTheHold` (Codex 1, and Gemini's cleanup-before-drain and anomaly-then-disconnect races), `testUnfinishedMessageAtStartConfirmationKeepsTheHoldUntilArchived`, `testAnomalousHeldTrafficIsNeverReleased` (Gemini's anomaly race), `testStoppedRecordThatCannotBeRetiredBlocksSyncingBehindRetry` (Codex 2), `testAnomalyWhoseDeferredLockCannotBeWrittenStillRevokesThePermit`, and the retirement backstops `testReleaseFailingAfterTheGateClearsLocksAtRetirement` (retirement settles; the next attempt retires first) and `testStoppedRecordWithAPendingLockIsRetiredWithFreeingBlocked` (revised in the ninth review);
- ninth review: `testDamagedPermitNeverHoldsTheGateAndSyncCompletesWithFreeingBlocked` (Codex 1), `testFullJournalAtRelaunchStillSendsTheCleanupStop` (Codex 2), the sweeps `testRelaunchSweepWithADamagedPermitEndsLocked` and `testRelaunchSweepWithAFullJournalEndsLocked`, `testOffBeforeAnAwaitedMessageCompletesLocksBeforeTheGateClears` (Gemini Low 1), `testLockKeptInMemoryIsRecordedByTheNextCoordinator` (Gemini Low 2), and in Core `testRevokingThePermitWithoutACoordinatorRequiresANewTrial` (a directory or a symbolic link under the permit's name is renamed aside, contents kept);
- tenth review: `testPendingLockNeverTurnsSyncNowIntoAReconciliationItCannotStart` (Codex 1), `testRetriedLockWhoseJournalClearFailsIsRecordedOnce` (Codex 2), `testPendingLockWithACoordinatorBlocksTrialsAndReservations` (pins `storageLockOutstanding`), `testNoTrialStartsOverADamagedPermit` and `testOffWhileTheJournalAndTheRevokerBothFailKeepsTheGate` (Gemini), the sweeps `testRelaunchSweepOverAnInterruptedTrialWithAnUnrecordableLock` and `testRelaunchSweepWithAJournalThatCannotBeUpdatedRecordsEachLockOnce`, and in Core `testRepeatedIncidentIsRecordedOnce` and `testWriteOnceRefusesANonRegularTargetWithoutLeavingATemporary`;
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
- every ACK gate, msg-7 encoding and `CommandPolicy`;
- the storage-freeing gates, except three additions: Core's `eligible` check now runs before the pending intent is saved instead of inside the write callback, Core's `confirm` check runs before a confirmed outcome is recorded (round 4), and Core's `revokePermit(of:)` and `revokePermit(in:)` let Keeper revoke the owner permit when no coordinator is installed, even before the archive opens (rounds 6 and 7). These can only remove the permit, never create one. Since round 8 the removal uses `unlink` after the regular-file check, so a directory swapped in fails instead of being removed recursively, and `SyncEngine.live` passes the resolved archive path, which Core's symlink check accepts. Since round 9 any other entry under the permit's name is renamed aside in the same directory instead of refused; no coordinator opens over one. The removal reads the entry with a single `lstat`, and one already gone counts as removed. `writeOnce` (review records, the permit) refuses a target that is not a regular file and removes its temporary file if it fails before publishing. None of these ever deletes an entry's contents or creates a permit.

STOP is the only new command use. It was already in the three-command allowlist (`KeeperRuntime.swift:15–22`).

**Pendant storage used** is now updated from every status reply that matches Keeper's request, in the preflight and in stop confirmation, including refused replies. The new `AutoSyncScheduler.State.storageObserved` records when, and the label reads "24% as of Dec 3, 11:40 PM".

## Root cause: what put the Pendant in batch mode

**No Keeper code path can start a batch without first writing a journal entry**:

- Every batch start goes through `SyncEngine.startBatch`. It writes the provenance mark, then `store.begin(record)` (line 1545), which appends `batchRequested`, before `send(.startBatch)` (line 1577).
- `startBatch` has two callers: the preflight completion (line 1483) and the storage-freeing follow-up observation (`observeFollowingBatch`, lines 1039–1040). Both go through the same function.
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

- **The text is saved, not live.** `StorageFreeingBatch.receive` (`PhoneStoragePolicy.swift:117`) produces "Unexpected page 2800364, session 270135". Keeper reports the rejection once per batch (`SyncEngine.swift:1483`) to `freeing.reportAnomaly`, which saves it as the coordinator's `state.message` (`StorageFreeingCoordinator.swift:227, 317`).
- **Each launch replays it.** On every launch, when storage freeing is installed, `installFreeing` re-reports a saved "locked" notice (`SyncEngine.swift:941`).
- **The diagnostics build records the replay with the current time.** Since f121cb0, while freeing is not in use, that report goes to `recordQuietStorageFreeing` (`SyncJournal.swift:670`), which stamps the entry with the current time.
- **The timestamp fits the first launch of the diagnostics build.** 87fdd41 was committed at 10:17:43 pm on Dec 3, and the entry is dated 10:19:55 pm, about two minutes later. No earlier build had a diagnostics file.

`testSavedLockIsReReportedAtLaunchWithoutAnyBatch` reproduces it: no radio command, no journal event, and the entry is dated at relaunch.

The saved text identifies the batch that caused the lock. It started at page 2800364, so it is the Dec 2 sync (window 2800364–2800372). That batch's first page belonged to session 270135, while the status's current session differed. `StorageFreeingBatch` requires every page to match the status's current session (`PhoneStoragePolicy.swift:114–118`; the scope comes from `window.session`, `SyncEngine.swift:1745`).

### Separate finding: storage freeing locks on ordinary syncs

The session rule above conflicts with recorded hardware behavior. In `keeper-real-page-sync.md`, no delivered page belonged to the status's current session; the pages came from earlier sessions. Any real batch whose oldest page is from an earlier session therefore locks storage freeing, so the first storage-free trial cannot pass on real data.

This branch does not change it, because the task forbids touching storage-freeing gates. It needs a design decision.

## Missing pages: oldest moved from 2800364 to 2801689 with no ACK

### Keeper sent no storage-free or ACK

- **Keeper's writes are limited to three commands.** They are status, batch start and batch stop (`KeeperRuntime.swift:15–22`). The stop command is `DownloadFlashPages{batch:false, realtime:false}`, which is not msg 7.
- **Freeing has one write path, and it needs a token.** The only storage-free write is `KeeperFreeingConnection.write` → `radio.writeStorageFree(token)` (`StorageFreeing.swift:281`). It requires an `AckBoundary.Token`.
- **The token cannot be created or encoded outside the coordinator.** `check-api.sh` verifies that the raw ACK encoder is uncallable, that the token has no public constructor, and that grants cannot be minted. A token comes only from `StorageFreeingCoordinator.perform`, after `planAfterSync`.
- **`planAfterSync` returned nothing on this phone, for two reasons:**
  - It throws for a rejected batch (`StorageFreeingCoordinator.swift:271`), and the Dec 2 batch was rejected (see above).
  - It returns nil unless the call is a supervised trial or `automaticEnabled`, which requires a qualified recorder (lines 103–104, 258). The trial never ran, and the lock clears qualification.
- **No freeing reservation was even opened.** After the lock, `suppressStorageWork` is set, so `confirmStop` never opens one (`SyncEngine.swift:2136`).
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

## Known limitations

- Anomaly evidence that lives only in memory is lost if the process dies before reconciliation; the unverified-batch hold makes such a death lock storage freeing instead of keeping qualification, but the evidence itself is gone. A lock raised with no coordinator installed is now kept in the journal (`storageLockPending`) and recorded by the next coordinator, with the permit revoked at once. Tracked in [#31](https://github.com/tinatsntx/pendant/issues/31).

## Not verified here

- Real hardware: the Pendant's response to STOP while another host has set mode 1, 2 or 3; whether mode 3 (Wi-Fi) honors `DownloadFlashPages{false,false}`.
- What set mode 1 on the owner's Pendant.
