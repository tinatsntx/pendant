# Pendant Keeper: iPhone App Build Plan (Codex builds, Claude reviews)

Revision 2, prepared 2026-11-17 by Claude for Tina and refreshed 2026-12-01. It replaces the 2026-10-30 version. §11 lists what changed and why.

**Roles**
- **Codex** writes the app code, using its iOS skills and plugins. I haven't verified those; Tina reports that Codex has them.
- **Tina** approves every step that touches a device or her account.
- **Claude** reviews each pull request, plus a final review on Tina's Mac. Claude's side also writes the PC tools and the device test scripts Tina runs; that coding is done by Opus 5.5 and checked by the reviewing model.

This plan authorizes nothing by itself. Every milestone that touches the Pendant, the iPhone, the Limitless account, signing or spending needs Tina's explicit approval when the time comes.

Evidence labels used below:
- **[E]** a primary source was read. Protocol sources are pinned in `pendant-plan.md` and `claude-response-to-iris-round2.md`. Apple pages marked "read 11-17" were re-read on 2026-11-17;
- **[I]** inference;
- **[U]** unknown, must be measured.

---

## 0. Where things stand on 2026-12-01

| Milestone | Status and evidence |
|---|---|
| **M0** | [E] Merged in [#1](https://github.com/tinatsntx/pendant/pull/1) at [`e893dc9`](https://github.com/tinatsntx/pendant/commit/e893dc96dc4df5022d49bddab60022d46c857975). CI passed and the PR reports 24 Swift tests. Tina approved a one-time merge before Claude's review. The post-merge storage findings are in §2.1 and the [M0 review packet](m0-review.md). |
| **M0.1** | [E] Merged in [#3](https://github.com/tinatsntx/pendant/pull/3) at [`0b6c622`](https://github.com/tinatsntx/pendant/commit/0b6c6223b1b36c99594089a306827a32745a1992). The PR and passing Linux CI cover kernel-lock release, interrupted writes and ledger recovery, protected-file pause, and scoped receipt validation. The pass list is empty and ACK remains compiled out. |
| **M1** | [E] Merged in [#4](https://github.com/tinatsntx/pendant/pull/4) at [`14bfe49`](https://github.com/tinatsntx/pendant/commit/14bfe49b2b6a0e91c6b283249377f28406e3b674). The signed build at [`37f55b2`](https://github.com/tinatsntx/pendant/commit/37f55b27f4c9e79a21db01d45b2d5d86fdec66ca) passed both protection-class trials, ten interruption trials, and the `bluetooth-central` provisioning launch on the iPhone on Nov 20. All four wired USB exports passed full SHA-256 verification. Bluetooth stayed inactive. The [M1 runbook](../ios/PendantKeeper/README.md) gives the acceptance criteria. |
| **M2** | [E] The signed build at [`27045c4`](https://github.com/tinatsntx/pendant/commit/27045c4bf5ba682fd8f93162a0b0d3efca6ff7ee) reached the Pendant through the existing iPhone connection on Nov 20. Both completed runs were partial: Battery Level was readable, Device Information was absent, and both disconnects were confirmed. See the [protocol audit and trial report](https://github.com/tinatsntx/pendant/blob/24bcff5d8c5a3736dc5bfb9029dbc7dd3f163d4c/docs/m2-protocol-review.md). `ios/m2-probe` at [`24bcff5`](https://github.com/tinatsntx/pendant/commit/24bcff5d8c5a3736dc5bfb9029dbc7dd3f163d4c) is open in [#6](https://github.com/tinatsntx/pendant/pull/6) and has yet to merge to `main`. |
| **M3** | [E] [#5](https://github.com/tinatsntx/pendant/pull/5) is open and stacked on `ios/m2-probe`. Two independent downloads on Nov 20 matched all 13 pages. Both USB copies decoded to identical playback. After SIGKILL, the recovery build retrieved all 13 twice on the first relaunch. The [trial report](https://github.com/tinatsntx/pendant/blob/aabc2def32603e2e0faa49894c2f19653dc3b3e1/docs/m3-iphone-trial.md) records the physical builds [`60443bc`](https://github.com/tinatsntx/pendant/commit/60443bc9638e04b876101548089c640534c8914e) and [`00d8ae4`](https://github.com/tinatsntx/pendant/commit/00d8ae4933f891c4360682cf0b035a608e9d7b3e). The later PR head [`aabc2de`](https://github.com/tinatsntx/pendant/commit/aabc2def32603e2e0faa49894c2f19653dc3b3e1) adds recovery when batch stop is unconfirmed and has [synthetic CI evidence](https://github.com/tinatsntx/pendant/actions/runs/44865661743). The remaining M3 acceptance work and the M4 blocker are in §4. |

**Order of work**
1. Phase 0 (§0.1). Confirm account access and reconcile the official archive first. [U] The repository does not establish current full coverage, two verified copies of the final top-up, or a final sync after Nov 20.
2. Finish review of #6 and verify the scope of the M0 protocol review (§5). Obtain Tina's merge approval for #6, then retarget #5 to `main` and recheck the review and CI on the resulting stack before seeking approval for #5.
3. Work on the offline M4 preparation while those reviews run. Keep ACK compiled out until all §4.1 gates are met. M5 follows M4 and M6 follows M5 (§4.2).

**The service clock applies to official recovery.** [E] The public announcement says existing Pendant customers are supported “throughout 2026” ([continuity plan](pendant-plan.md#21-limitless-service-and-export)). [I] That leaves about 30 days from Dec 1 to the Dec 31 planning horizon. The continuity plan also records Tina's earlier account email giving Dec 1. [U] The effective cutoff and timezone for this account are unconfirmed. Start the service-dependent work immediately if access still works. Treat Dec 31 as the planning horizon, subject to any earlier account-specific limit.

### 0.1 December targets for the official archive (Tina)

| Target | Work |
|---|---|
| **Dec 1** | Check account access and read the latest account-specific notice. If access is already gone, record what could not be recovered and verify the copies already held. Preserve the existing pairing and the installed Limitless app. |
| **Dec 1–7** | While access works, sync pending recordings through Limitless and record the queue status and app-reported firmware. Request missing or suspect date ranges with audio included. Fetch a GET-only API top-up if already approved and available. Keep the source exports and manifests. |
| **Dec 8–20** | Reconcile date coverage, record gaps and decode failures, and retry missing ranges while official recovery is still available. Run `archive_verify.py scan`, then verify two independently recoverable encrypted copies with `check-copy` and restore-test them. Repeat the top-up while access works. |
| **Dec 21–27** | Aim to finish the final official sync and export in this window, or sooner if the account notice requires it. Record the observed queue status, verify the final top-up on both copies, and decide whether to keep recording afterward (§9). |
| **Dec 28–30** | Leave time for failed exports, gaps and restore checks if access remains. Dec 31 is the public end-of-year planning horizon. The last usable day and the post-cutoff app behavior remain [U]. |

Official sync, in-app export, API retrieval and official recovery of any opaque or encrypted recordings must happen while the relevant service path works. Local archive verification and restore, the USB receipt/replay work, and the M4–M6 engineering can continue offline. A clean M4 window may be easier to establish while the official fallback is available [I]. M4 still needs fresh evidence of the Pendant's oldest retained page (§4.1).

### 0.2 The one-paragraph version

`PendantCore` is a small Swift package with an iOS file-protection helper and no network access. It holds the protocol reader and encoder, the raw-page archive and ledger, and the **contiguous-verified ACK boundary**. An acknowledgment frees the Pendant's copy, so the boundary can advance only through pages saved, verified and copied off the phone. M0.1 and the M1 SwiftUI shell are merged. The separate M2 probe has read metadata through the existing iPhone pairing, and M3 has recovered a bounded recording after an interruption. The next gate is proving a clean cumulative range and its independent copy before any deletion trial. Background reliability, transcription and search follow in separate milestones. Claude reviews each milestone PR and does the final build, test and audit on the Mac.

---

## 1. Hard rules for Codex (paste these into every Codex task)

1. **No Pendant contact, no device commands and no Bluetooth testing by Codex.** Codex writes code and tests only. Tina runs anything that touches hardware, step by step, after approval.
2. **Destructive commands must not exist in the code.** The protocol layer must make these unrepresentable, with no enum case and no encoder:
   - Unpair (msg 15);
   - factory reset, reset, clear storage;
   - firmware update / DFU;
   - `SetServerPublicKey`, which turns on Pendant encryption [E pendant-cli];
   - LED or other settings writes.

   A unit test scans the source and fails if any of them appear.
3. **ACK (msg 7, `AcknowledgeProcessedData` / `DeleteFlashPage`, cumulative "up to index") [E both codebases] is allowed only through `AckBoundary`.**
   - `AckBoundary` returns N only if **every** page from the device-reported oldest page through N meets all of these:
     - it is in the ledger with **raw bytes saved, fsynced, read back and hash-verified**;
     - it has **second-copy evidence** (§3.3). Under the Keeper policy Tina approved on 2026-12-02 (below), a verified phone copy that has aged as that policy requires stands in when the archive has no second copy;
     - from M4 on, its audio **decoded with libopus without error**.
   - Gaps, failed decodes, pages that look encrypted and unknown pages all **block** the boundary. A page with no audio blocks it too, unless its class is on the approved pass list (§3.4). That list is empty until Tina approves entries on M3 evidence.
   - **2026-12-02, Tina approved Phone copy + iCloud Backup for Keeper.** Include raw pages and their ledger in the encrypted iCloud device backup. Exclude Derived Audio, Transcript Library caches and Exports. A verified copy on the phone must age for 24 hours (configurable floor 6 hours). Verify the second copy when the archive has one. Reserve the newest 64 verified pages by default.
   - Require a fresh, correlated downloads-OFF status on the same connection and scope. Reverify the cumulative boundary immediately before submission. An unresolved fault, gap, recovery/conflict evidence or scope change blocks the write. Journal and fsync the intent first. Reconcile pending requests by observation after relaunch.
   - The owner initiates the first storage-free trial, covering at most 32 eligible pages. Check reclamation and the following complete batch before enabling automatic freeing. An anomaly locks it until the owner repeats the trial. Provide an off switch. The PC-signed v4 receipt mode remains available in Core. [Keeper integration](keeper-storage-freeing.md)
4. **Network only from the AI networking module, only to providers the owner configured.** (Amended 2026-12-03 in AI phase 1b, as approved in [keeper-ai-design.md](keeper-ai-design.md) §4.1 and decision 1; until then the rule was "No network, ever".)
   - Keeper makes network requests only from the AI networking module, `PendantModelsTransport` (`ios/PendantAssistant/Sources/PendantModels/Transport`), only to endpoints listed in the owner's model configuration, and only for features she switched to home-network or cloud models in AI settings. Cloud endpoints must use https; plain http is allowed only for a home-network address. Requests use an ephemeral session with no cookies or cache, and redirects are refused.
   - Recordings and days marked Private never leave the phone. No background request is made unless the owner turned on background use for that feature.
   - Still no analytics, crash reporting, telemetry, accounts or cloud speech-to-text. No other Keeper code may make a network request.
   - No runtime model downloads by Keeper: WhisperKit must be configured with `download: false`, a bundled `modelFolder` and a local tokenizer [E WhisperKit downloads from Hugging Face by default].
   - **System downloads.** Two downloads by iOS are allowed, each started only from the owner's tap and never by Keeper's own code: Apple's on-device speech model via AssetInventory (approved 2026-12-02), and Apple Translation language packs (approved with the AI plan, 2026-12-02).
   - **Linkage checks, in both builds.** The build without `KEEPER_AI_NETWORK` (`-xcconfig Config/NoAINetwork.xcconfig`) must pass `check-network-linkage.sh` unchanged: no `URLSession`, `Network.framework` or HTTP client linked at all. The default build, with the flag, must pass `check-ai-network-linkage.sh`: only `PendantModelsTransport` may import a networking API, and no networking library other than Foundation's URL loading may be linked. A source test also fails if `URLSession` or `Network` appears outside `PendantModels/Transport`.
   - 2026-12-02 — Tina selected “Offload to iCloud Drive” for older original recordings. Only Apple's ubiquity container file APIs may transfer these originals and their per-page manifests. iOS performs the transfer. Transcripts, summaries and search remain on the phone.
5. **Allowed dependencies:**
   - Apple frameworks;
   - WhisperKit (MIT);
   - an Opus decoder (libopus, BSD);
   - SQLite (system).
   - Anything else needs Tina's approval and a license note in `NOTICE`.
6. **Synthetic data only** in tests and fixtures: TTS or tones, and Omi's synthetic golden fixtures (MIT, with attribution). No real recordings in the repository; the `.gitignore` already blocks audio and zips.
7. **Cite the source for every protocol detail.** Each one must cite a pinned file and line in Omi `fab07e226686d94f8ae506f5f83c64de947f53b6` or pendant-cli `5e0eace94042096a74944861cc4d60060cd3aa8f`, in a code comment. If the two disagree, or neither covers the detail, write `// UNVERIFIED` and add a test that fails safe.
8. **Never touch the Limitless app or account.** Never suggest uninstalling it. Never send the Limitless API's DELETE endpoints. Keeping the official app away from the Pendant during later milestones is Tina's own reversible step (§4, M3), never an uninstall.
9. **Every PR includes the safety checklist from §7 with each box answered. Codex opens PRs and does not merge them.** A PR that touches the protocol, the ledger, storage or the BLE layer merges only after Claude's review. If Tina instructs a merge without it, the PR records that, and the review becomes a post-merge item that must close before the next milestone that builds on that code is merged.
10. **Never remove or replace the Pendant's pairing.** No call, and no instruction to Tina, that forgets, unpairs, removes or re-pairs the accessory, including AccessorySetupKit's `removeAccessory`. The source scan covers it. The Pendant keeps one bond [E]. If the iPhone loses its half, the only documented way to pair again is a factory reset [I from pendant-cli's README], which wipes the Pendant.
11. **No state that needs a person to repair files by hand.** After a kill, a crash or a restart, the app reopens its archive by itself, keeps every byte it finds as evidence, and recomputes the boundary from the files. A real fault (a hash mismatch, a conflicting replay, a full disk) stops capture and ACK, and is shown and cleared in the app's own screens.
12. **When the app cannot read its own files, it pauses.** If iOS reports protected data unavailable (§3.2), the app stops downloading and waits. The audio stays on the Pendant. This is not a fault and must not be recorded as one.

---

## 2. What we know and what we don't

| Topic | Status |
|---|---|
| End of service | [E] The public commitment runs through 2026. The continuity plan records Tina's report of an October 1 account email giving December 1. [U] Account access on December 1, the applicable cutoff and its timezone. See §0.1 |
| After the cutoff | [U] Whether Limitless can still connect, download or ACK once its service is gone. It stayed closed for M3. Preserve the pairing and verify the behavior before daily use |
| BLE service / write / notify | [E] `632de001` / `632de002` / `632de003` `-604c-446b-a80f-7963e950f3fb`, plus the standard Battery (0x180F) and Device Information services |
| Framing | [E] Protobuf wrapper `{1 index, 2 seq, 3 num_frags, 4 payload}`, reassembled by index and sequence. Commands carry `RequestData` in field 30. Omi's Swift encoder: `app/ios/Runner/Limitless/LimitlessProtocol.swift:86-126` |
| Non-deleting commands | [E] SetCurrentTime = 6, DownloadFlashPages = 8 `{1: batch, 2: realtime}`, GetDeviceStatus = 21 (oldest/newest page, free/total pages). **6 and 8 still change device state** (clock, mode), so they are "non-deleting", not "read-only" |
| Storage page | [E] A storage buffer carries session (2) and index (5) fields (`LimitlessProtocol.swift:228-229`). The two codebases disagree on audio extraction: Omi finds frames by their first byte (`:426`), pendant-cli uses explicit fields 4/5. M3 saved the full storage buffers within its test window and verified their hashes before comparing playback. [U] Full framing and page-class coverage beyond that window |
| Page length | [U] Omi's `framesPerFlashPage = 8` and `secondsPerFlashPage = 1.4` do not agree (`app/lib/services/wals/wal.dart:13-14`, read 11-17). M3 measured 17.74 s across a 13-page recording window. The report does not establish a fixed page length, sustained rate, or files per day |
| Audio | [E] The source references describe Opus, 16 kHz mono, 20 ms frames. M3's two USB captures decoded to the same 283,840 mono PCM samples at 16 kHz. [U] A recorded per-page libopus attestation and framing evidence suitable for advancing the boundary |
| Bonding | [E] The pinned sources describe one bond at a time. M2 read standard metadata and M3 downloaded a bounded recording window through the existing pairing on the same iPhone. [U] What the first M2 prompt was, and what a different host or AccessorySetupKit migration would do to this bond |
| AccessorySetupKit (ASK) | [E, read 11-17] An ASK app gets no Bluetooth permission prompt, and its `CBCentralManager` reports powered-on only when the app has paired accessories and returns only those in scans. The picker finds accessories by service UUID or company ID in their advertisement. Apple documents a one-time migration for an accessory the app already manages through CoreBluetooth, using the peripheral's identifier; a `CBCentralManager` must not be created before that migration finishes. [U] Whether an accessory bonded through another developer's app can be added by picker or migration; what removing an ASK accessory does to the bond. See §3.5 |
| iOS background | [E, read 11-17] TN3115 (updated 2025-09-15 for iOS 26): an app is relaunched "if and only if" it is waiting on a specific Bluetooth event that then occurs. Relaunched after: removal from memory, a crash, a restart (with a passcode, not until the first unlock). Not relaunched after: a force-quit, or Bluetooth switched off in Settings. Relaunched after a Control Center Bluetooth toggle, but from iOS 26 only for ASK apps. The force-quit row also cites that ASK note without explaining it [U]. No timing guarantee |
| Files while locked | [E, read 11-17] `completeUnlessOpen`: a file can be created while locked, but once closed it cannot be opened again until unlock; a file opened while unlocked stays usable. `completeUntilFirstUserAuthentication` (the iOS default): usable any time after the first unlock following a restart. The 10-30 plan named the first class without working through what it forbids. See §3.2 |
| Durable writes on Apple systems | [E] M0.1 uses `F_FULLFSYNC` on Darwin ([#3](https://github.com/tinatsntx/pendant/pull/3)). [U] Physical power-loss durability, which needs separate evidence from a process kill |
| Signing | [E] Signed M1 Debug and Provisioning builds ran on Tina's iPhone, and the Provisioning report listed `bluetooth-central`. M2 also ran signed. [U] Personal Team versus paid team, renewal and expiry behavior, and AccessorySetupKit provisioning. The signing selection stays local ([M1 runbook](../ios/PendantKeeper/README.md#signing-and-installation)) |
| Mac and iPhone | [E] The M1 trials used macOS 26.6.2 and Xcode 26.6 (17F113), an iPhone 17 simulator on iOS 26.5, and the physical iPhone 16 Pro on iOS 27.3 ([#4](https://github.com/tinatsntx/pendant/pull/4)). [U] Exact Mac hardware model |
| Encryption | [U] Pending pages may be encrypted to a Limitless key. Preserve them through the official sync before any transition. If M3 finds encrypted pages, see §4 |
| Pendant firmware | [E] Limitless displayed `v1.1.20` in both completed M2 runs, and the M3 report identifies the tested model as `LS-PT-01`. [U] Independent firmware readback. M2's standard Device Information service was absent |

**Minimum iOS target:** iOS 18, because AccessorySetupKit requires it. [E] The iOS 27.3 trial phone already meets this target.

### 2.1 What the post-merge read of M0 found

None of these makes M0 unsafe: there is still no way to send an ACK. Each one would make the app stop, on a phone, with no way for Tina to restart it.

| # | Finding | Where | What happens on an iPhone | Fixed in |
|---|---|---|---|---|
| 1 | The write path reopens files it has just closed, and sets the protection class after writing | `DurableFiles.swift:60-69`, `:72-81`; `Ledger.swift:69` | With `completeUnlessOpen`, the first page captured on a locked phone fails. That failure halts the archive (finding 2) | M0.1 |
| 2 | A dead process locks the archive | `Archive.swift:32-34`, `:48-58`, `:106-109` | `.writer-lock` survives any kill, crash or storage error, and the next launch refuses to open. iOS removes background apps from memory as a matter of course, and nobody can inspect files inside an app's container by hand | M0.1 |
| 3 | A torn last ledger line is permanent | `Ledger.swift:42` | A kill during an append leaves a line with no newline; every later launch rejects the ledger. Right for a PC tool with an operator, fatal on a phone | M0.1 |
| 4 | The whole ledger is held in memory and re-read at every boundary check | `Ledger.swift:34`, `:77-80` | Memory and time grow without limit in an app meant to run for years | M0.1 |
| 5 | The "second copy" is a second folder | `Archive.swift:88-98`, `:123-128` | Two folders on one phone are one copy. The boundary cannot honestly advance until §3.3 says what the second copy is | M0.1 (interface), M4 |
| 6 | Only audio pages pass the boundary | `AckBoundary.swift:32` | The first no-audio or unrecognised page stops the boundary for good. Omi's fixtures include such pages, so real Pendants probably produce them [I]. With ACK stuck, the Pendant fills, stops recording and blinks red [E help page] | M0.1 (mechanism), M3, M4 |
| 7 | "Audio" means "looks like Opus" | `FlashPage.swift:61-72`, `:109-115` | No decoder has run. The strict layout M0 requires comes from pendant-cli where it disagrees with Omi, so real pages might never qualify [U] | M3 |
| 8 | `fsync` only | `DurableFiles.swift:66`, `:81` | A sudden power loss could lose pages already marked verified | M0.1 |

What M0 got right, and M0.1 must keep: no ACK encoder exists, a boundary token cannot be forged, raw bytes are saved before parsing, a conflicting replay is quarantined and never overwrites the original, and fragment reassembly has memory limits.

---

## 3. Architecture

```
ios/
├─ PendantCore/            Swift package. Pure Swift, Foundation only, no network.
│   ├─ Wire                varint/protobuf subset, BLE fragment reassembly
│   ├─ CommandPolicy       ONLY setTime, getStatus, downloadPages; ack gated
│   ├─ FlashPage           raw page + Opus-frame extraction + page class
│   ├─ Ledger              append-only segments, scoped by device / session / epoch
│   ├─ AckBoundary         highest contiguous verified index; reasons it is blocked
│   ├─ Archive             on-disk layout, recovery, second-copy evidence
│   ├─ OggOpus             Ogg Opus writer
│   └─ Tests               golden fixtures, synthetic sequences, real-kill tests
├─ PendantKeeper/          iOS app (SwiftUI)
│   ├─ BLE/                CoreBluetooth central, state restoration,
│   │                      ProbeMode (separate build); AccessorySetupKit from M5
│   ├─ Capture/            BLE → archive pipeline, pause/resume, backpressure
│   ├─ Decode/             libopus (from M3)
│   ├─ Transcribe/         WhisperKit (bundled model) in BGProcessingTask
│   ├─ Search/             SQLite FTS5 over transcripts → audio offset
│   ├─ Export/             one file per day by cable; receipt import
│   └─ UI/                 Status, Faults, Day timeline, Playback, Search, Settings
└─ NOTICE                  MIT attributions (Omi, pendant-cli), model licenses
```

**Archive layout.** `archive_verify.py` must be able to verify an app export on the PC.

```
archive/
  raw/YYYY-MM-DD/d<len>-<device>-s<session>-e<epoch>/<index>.page   original page bytes
  audio/YYYY-MM-DD/HHMMSS-<scope>-<firstIndex>-<lastIndex>.ogg      playable audio
  ledger/<segment>.jsonl          append-only; a new segment per launch
  receipts/<range>.json           receipt-mode evidence imported from the PC (§3.3)
  quarantine/                     conflicting replays; blocks the boundary
  recovery/<launch>/              anything set aside during recovery; never deleted
  transcripts/YYYY-MM-DD.md       daily Markdown (works with Obsidian)
```

**Capture pipeline**

1. Receive fragments and reassemble them.
2. Create the page file with its protection class, write the **raw bytes**, force them to storage, read them back through the same open handle, compare hashes, close, and rename into place.
3. Only then parse the page and assign its class.
4. Append the ledger entry through the segment's open handle, and sync it.
5. Recompute the boundary from the last checkpoint.
6. Only in builds where ACK is enabled, and only after Tina has approved Milestone 4: re-verify the whole range, then send `ack(upTo: boundary)`.
7. On a full disk or corrupt data, stop the download and show why. Never ACK in that state.
8. If protected data becomes unavailable, pause (rule 12).

### 3.1 Storage states and recovery

The archive is always in one of four states, and the app shows which:

| State | Meaning | How it ends |
|---|---|---|
| Ready | Capture can run | n/a |
| Recovering | The last process did not close cleanly | By itself, at launch |
| Paused | iOS will not let the app read its files yet | By itself, when the phone is unlocked |
| Faulted | Evidence of damage: hash mismatch, conflicting replay, full disk | Tina reads the reason in the app and clears it there |

Recovery rules:
- **Nothing is deleted or overwritten.** Leftover temporary files, a ledger with a torn last line, and anything unexpected are moved to `recovery/<launch>/`.
- **The raw page files are the truth; the ledger is a record that can be rebuilt.** Every ledger field can be recomputed from a page file and its path. After a torn or missing ledger, the app rebuilds entries by re-reading and re-hashing the pages.
- **A page file with no ledger entry is unverified** until it is re-read or downloaded again. No ACK has covered it, so the Pendant will deliver it again, and an identical replay is harmless.
- **The process lock and the fault marker are separate.** A lock left by a dead process is stale by definition, because iOS runs one copy of the app. A fault marker carries its reason and outlives restarts.
- **The boundary is always recomputed from files after recovery**, never trusted from before the kill.
- Before an ACK, the final sync of the range uses `F_FULLFSYNC` (finding 8).

### 3.2 File protection

`completeUnlessOpen` lets the app add and verify new pages while the phone is locked, but it cannot reopen anything already closed. So until Tina next unlocks the phone there is no boundary check, no recovery after a background relaunch, and no overnight transcription. With the default class all of that works while locked. The price is weaker protection: on a phone that has been unlocked once since its last restart, the files can be decrypted while it is locked, which is how most apps' data is stored.

**Recommendation: the default class (`completeUntilFirstUserAuthentication`) for the archive.** The design then has one behaviour instead of two, and overnight transcription stays possible. [E] M1 measured both classes. The default allowed 15 commits after lock and a fresh closed-page read. `completeUnlessOpen` allowed 27 commits and denied the fresh read. Both archives were ready after unlock. The later M3 PR head `aabc2de` sets `CompleteUnlessOpen` on capture files and was verified with synthetic inputs. [U] Tina's production choice (§9). Recordings with separate handling rules weigh toward the stricter class and its costs.

### 3.3 What counts as the second copy

The agreed rule is that a page can be ACKed only when it is verified on two copies (round-2 response, §2.1). The app has no network code of its own (rule 4), so the original design took the second copy off the phone by cable and proved it with a receipt. On 2026-12-02 Tina approved a different policy for Keeper (rule 3). Both modes are described here, and each requirement below belongs to one of them.

**Keeper's approved policy: Phone copy + iCloud Backup.** This is the mode the app runs in. It needs no cable receipt.

- **The off-phone copy.** The raw pages and their ledger are included in the encrypted iCloud device backup. A verified copy on the phone must age for 24 hours (configurable floor 6 hours) before it counts, which gives iOS a backup opportunity. Keeper can check that a file is eligible for backup, but only iOS knows whether a particular backup finished, so for a time the phone can hold the only copy.
- **The boundary** is the highest contiguous index whose page is verified on the phone and has aged as required. The newest 64 verified pages are held back by default. If the archive has a second copy configured, that copy is verified as well.
- **The first deletion** is a supervised trial that Tina starts, covering at most 32 eligible pages. Automatic freeing stays locked until reclamation and the following complete batch have been checked, and an anomaly locks it again. The contract is in [Keeper integration](keeper-storage-freeing.md).

**PC-receipt mode.** It remains available in `PendantCore`. The requirements in this list apply only in this mode.

- **Export receipt.** Tina exports a range to the PC over the cable, one file per day. `archive_verify.py` scans it with a full decode, copies it to the second drive, checks the copy, and writes a small receipt: the scope, the first and last index, and one hash computed over the per-page hashes. Tina copies the receipt back to the phone. The app recomputes that hash from its own ledger, and if it matches, those pages have second-copy evidence.
- **The boundary** is the highest contiguous index that is verified on the phone **and** covered by a receipt. If a receipt is unavailable, the boundary stays blocked.
- **The Pendant is the slack.** It holds about 35 hours of speech [E help page], so an export is needed every few days, not every day. The app shows how full the Pendant is and how long since the last receipt, and alerts below a free-page threshold. It never ACKs without a receipt by itself.

[E] M0.1 validates a scoped receipt against every original raw page. The [receipt format](../ios/PendantCore/README.md#preservation-and-recovery) is documented. [U] Tina's approval of the cable-receipt workflow and exact off-phone destination (§9), the PC-side generator and an end-to-end receipt round trip. Those are needed before receipt mode is used for a deletion. They do not gate Keeper's approved policy.

### 3.4 Pages that are not audio

M0 passes only pages classed as audio. The agreed rule let other pages pass once they were preserved and classified. Without that, one odd page stops ACK forever (finding 6).

- The M3 report covers one bounded recording. The complete census of observed page classes, with counts and examples from synthetic recordings, is still due before an M4 deletion trial [U].
- A class joins the pass list only through a reviewed code change that names the class, cites the M3 evidence and records Tina's approval. A pass-listed page still needs its raw bytes verified, and must meet the same second-copy condition as any other page (§3.3).
- Never on the pass list: a page that looks encrypted, a malformed page, or a gap.
- If such a page turns up in daily use, the app stops ACKing, says which page and why, and keeps downloading and archiving the pages above it.

### 3.5 How the app reaches the Pendant

- **M2 to M4 use classic CoreBluetooth, with no AccessorySetupKit.** [E] Both completed M2 trials used `retrieveConnectedPeripherals(withServices:)` to reach the already-connected Pendant, and M3 used the existing pairing. The probe also has a short scan fallback. Keep the bond in place and stop if iOS asks to pair. The first M2 run ended before device selection, and the prompt the operator reported accepting is unidentified [U].
- **AccessorySetupKit comes at M5, by migration.** Apple's documented route for an app that already manages an accessory through CoreBluetooth is a one-time migration using the peripheral's identifier [E]. It needs its own approval. M2 and M3 used separate test targets, so the intended daily app's ability to migrate this accessory under its own identity remains [U].
- **Why not AccessorySetupKit first.** An ASK app can see only accessories added through its picker [E]. The picker finds accessories by their advertisement [E], and whether a Pendant that is already connected to this phone advertises at all is [U]. What the picker's pairing step does to an existing bond is [U], and so is what removing an ASK accessory does to it. With one bond and a factory reset as the only documented way back, those unknowns should not be the first thing tried.
- **The cost of waiting.** From iOS 26, a non-ASK app is not relaunched after a Control Center Bluetooth toggle [E TN3115]. That matters for all-day use (M5). It does not matter for M2–M4, which Tina runs with the app open.

---

## 4. Milestones and gates

Each milestone ends with a PR that Claude reviews.

| # | Milestone | Needs | Done when (acceptance tests) | Stop if |
|---|---|---|---|---|
| **M0** ✔ | `PendantCore` package and tests | Merged | [E] PR #1, `e893dc9`. The M2 source audit covers the pinned protocol sources. [U] Whether the full citation review required by rule 9 has been signed off (§5) | n/a |
| **M0.1** ✔ | Storage that survives a phone (findings 1–6 and 8) | Merged | [E] PR #3, `0b6c622`. Linux CI exercises recovery with 1,000 process kills. The receipt validator and empty pass list are in place. [U] A documented 1,000,000-entry scale result. The PC-side receipt generator and physical power-loss evidence are still open | Any recovery path deletes or overwrites bytes |
| **M1** ✔ | Offline iPhone shell and synthetic storage trials | Merged | [E] PR #4, `14bfe49`. Both file-protection trials, all ten interruptions, the signed Provisioning launch and four verified USB exports are recorded. [U] The signing team and renewal behavior | The app needs a device and signing path that can reproduce the run |
| **M2** | **Read-only probe (T-C)** | Before a repeat: verified Phase 0, protocol citation review (§5), preserved pairing and Tina's explicit approval | [E] Tested on Nov 20, PR #6 open. The separate build used classic CoreBluetooth and an already-connected route in both completed trials. Both were partial. Characteristic writes, proprietary status, download and ACK were absent. [U] The first prompt and the 77% versus 100% battery discrepancy in the charger trial | Unexpected prompt, changed pairing or disruption to the official connection. Stop and report |
| **M3** | **Non-deleting download (T-D)** | M2 review and merge. Tina approves each further hardware run and how Limitless is kept closed for it | [E] PR #5 records two identical downloads and offline playback, plus two qualifying interruption trials. The first run needed a second relaunch after timeout. The recovery build fetched all 13 pages twice in nine seconds on the first relaunch. [U] Five mid-download kills on the candidate build, full exported Ogg and per-page libopus evidence, full page-class and framing census, sustained download and page rates, and session/index behavior beyond the recorded reconnects | Missing pages on repeat, encrypted pages, unknown framing, or an unconfirmed stop that does not preserve recovery state |
| **M4** | **Gated ACK (T-E)** | M3 gates closed, a clean oldest-to-boundary range, the second-copy condition for the mode in use (§3.3), positive decode evidence and Tina's explicit approval (§4.1) | Synthetic pages only, phone unlocked. Re-verify the whole range before the first short ACK. The free-page change matches the expected count, pages above the boundary are still delivered, and ACKed pages do not return. In receipt mode: five cycles, including one with the receipt withheld and no boundary movement. Under Keeper's approved policy: the supervised first trial and the follow-up batch that rule 3 requires, with automatic freeing locked until they pass | Any unverified predecessor, a missing receipt in receipt mode, uncertain range, unexpected free-page change or lost item above the boundary |
| **M5** | All-day reliability | M4 and separate approval for AccessorySetupKit migration | Verify the existing bond still works after migration. Run 1 h then 8 h locked, five range-loss and reconnect cycles, force-quit, restart, Control Center and Airplane Mode cases, full disk, low battery, storage alerts and signing interruption. Capture pauses and resumes across lock and unlock when required, without a fault. Measure launch time, memory and boundary latency with 30 days of synthetic pages. Account for every gap and report measured battery life | Silent loss, unexplained gaps, or a pairing request during migration |
| **M6** | Transcribe, search, export | M5 | Bundle WhisperKit's model and tokenizer. Process while charging, and only when unlocked if the stricter protection class is used. Report word error rate on the synthetic script. Search jumps to within ±2 s of a known phrase. Verify a day's PC export with `archive_verify.py scan` | Unacceptable thermal or battery cost, or any network access |

The physical M3 results cover repeat downloads, playback and recovery after process termination. [M3 iPhone trial](m3-iphone-trial.md)

### 4.1 M4 needs a clean cumulative window

[E] The final M3 trial reported oldest page **2610595** and captured synthetic test pages **2610599–2610611**. M3 discarded **2610595–2610598** in memory. A cumulative ACK through 2610611 would also cover those four unverified pages. The M3 window cannot serve as a synthetic-only deletion trial. See the [M3 trial report](https://github.com/tinatsntx/pendant/blob/aabc2def32603e2e0faa49894c2f19653dc3b3e1/docs/m3-iphone-trial.md#implication-for-m4).

Before Tina approves an M4 test, review a procedure to establish a fresh window whose device-reported oldest page is the first verified synthetic page. While the official sync still works, it can preserve older recordings. [U] Whether it clears all predecessors or enables a clean window. Verify the actual oldest page and the scope of the contiguous range at the trial. If predecessors remain unverified, keep ACK compiled out and continue with non-deleting capture or synthetic replay. Preserve the existing pairing throughout.

The second-copy condition must hold for the full candidate range from the oldest page. In receipt mode that is a receipt covering the range. Under Keeper's approved policy it is a verified phone copy of every page, aged as rule 3 requires. Positively decode each audio page with libopus, and require separate approval for any verified non-audio class. The approved pass list stays empty until that approval. Refresh status and re-verify the original raw bytes, the held copy and the evidence immediately before any approved send. A gap, prior page, unknown epoch or failed decode blocks the trial, and so does a missing receipt in receipt mode.

### 4.2 Next steps for M4–M6

1. **M4, start offline in December.** Prepare synthetic replay and fault tests for the four-page predecessor case, and Tina's trial script. The PC receipt generator and the USB export/import round trip are receipt-mode work and do not gate Keeper's supervised trial. Close the remaining M3 evidence items and obtain Tina's clean-window approval before the physical trial, which she starts herself (rule 3). If the clean window is still unproven when official service ends, continue non-deleting work offline.
2. **M5, after M4.** Confirm which app identity will migrate and how the existing pairing will be preserved. Get Tina's approval for migration and the reliability runs. Use the matrix above and decide daily file packing, alerts and signing renewal from those measurements. In receipt mode an absent receipt blocks ACK. The 30-day storage load is synthetic and the reliability work can extend into 2027.
3. **M6, after M5.** Confirm Tina's transcription schedule, retention and backup choice. Benchmark bundled offline transcription, time-linked search and a full export/restore. Local processing of preserved recordings and app exports can continue after the service horizon.

**If encrypted pages appear.** Preserve the raw bytes and block the boundary. Use official sync for recovery while it remains available. [U] Later recovery without Limitless. Any change to the pairing, firmware or key would require a separate written proposal and Tina's explicit decision outside this plan.

**Daily-use claim:** only after N consecutive days with page continuity of at least 99.9%, zero unverified ACKs, and in receipt mode every receipt passing the verifier. Tina chooses N.

---

## 5. How Codex and Claude work together

- **Repository:** `tinatsntx/pendant` (private), under `ios/`. One branch per milestone (`ios/m0.1-storage`, `ios/m1-shell`, …). Codex opens a PR per milestone and does not merge it.
- **The review gate** is rule 9. M0 went in under the exception. [E] The [M2 source audit](https://github.com/tinatsntx/pendant/blob/24bcff5d8c5a3736dc5bfb9029dbc7dd3f163d4c/docs/m2-protocol-review.md) compares M0 and M0.1 with both pinned sources. [U] A recorded independent line-by-line sign-off. Confirm its scope before approving a dependent merge.
- **CI:** the GitHub Actions workflow runs `swift test` and the API checks on Linux for `PendantCore`. Private repositories get a limited free allowance of Actions minutes. iOS builds run on the Mac, not in CI, unless Tina later chooses a hosted macOS runner (a cost category).
- **Claude's review of each PR** can be done from Windows: it is a code read, plus running the tests if Swift is available.
- **The final review on the Mac** (§8) adds the build, on-device synthetic tests and the audits that need Xcode.
- **Codex's limits:** it has no device access. Tina runs device steps from a short script written for that milestone on Claude's side.

---

## 6. Copy-ready Codex prompts

### Archived prompt for M0.1 (merged)

> Continue in the private repo `tinatsntx/pendant`. Work on branch `ios/m0.1-storage` from `main` and open a PR when done; do not merge it. Read `docs/iphone-app-plan.md` (revision 2) first. §1 is mandatory. §2.1 lists the findings to fix, and §3.1–§3.4 specify the behaviour. Change only `ios/PendantCore`, its tests and its CI workflow.
>
> Implement:
> 1. A write path that never reopens a file it has closed: create the file with its protection class, write, sync, read back through the same handle, compare hashes, close, rename, sync the directory. Use `F_FULLFSYNC` on Apple platforms where §3.1 requires it.
> 2. The protection class as one setting, defaulting to `completeUntilFirstUserAuthentication`.
> 3. The four archive states of §3.1. Separate the process lock from the fault marker. Recover automatically after a process death, moving leftovers to `recovery/<launch>/` and deleting nothing.
> 4. Ledger segments: a new segment per launch, appended through one open handle, with bounded memory and no whole-ledger re-read. A torn last line is set aside and the entries are rebuilt from the raw page files.
> 5. A boundary checkpoint, so evaluation resumes from the last verified index, plus a full re-verification call for use before an ACK.
> 6. Second-copy evidence as an interface with two sources: a readable backup folder, or export receipts as §3.3 describes. With neither, the boundary is blocked with its own reason.
> 7. The pass list of §3.4 as a named, empty constant, and a `decodeVerified` requirement that nothing can satisfy yet.
>
> Tests:
> - a real-kill test: a child process captures synthetic pages and is killed with SIGKILL at random points 1,000 times; every reopen succeeds unaided, no verified page is lost, the boundary never passes an unverified page, and no byte is deleted or overwritten;
> - a cannot-reopen test, with reopening closed files made to fail: new pages are still captured and everything else pauses without a fault;
> - a ledger scale test at 1,000,000 entries with bounded memory;
> - every existing M0 test still passing, or changed with a stated reason.
>
> Do not add an ACK encoder. No network code, no dependencies, no real audio, no device interaction. Finish with the PR description containing the §7 checklist with each item answered.

### Archived prompt for M1 (merged)

> Continue in `tinatsntx/pendant`, branch `ios/m1-shell` from `main`, after M0.1 is merged. Read `docs/iphone-app-plan.md`; §1 is mandatory. Implement only Milestone M1 as §4 defines it: the SwiftUI app shell with BLE code present but inactive, the network-linkage test, and the three on-device storage tests (locked phone under each protection class, kill, provisioning) driven by synthetic pages with no Bluetooth. Each on-device test is a build plus a written step-by-step script for Tina, and writes its results to a file she can export. Do not run anything on a device. Do not add AccessorySetupKit keys. Open a PR with the §7 checklist answered; do not merge it.

### Template for later milestones

> Continue in `tinatsntx/pendant`, branch `ios/m<N>-<name>`, from `main`. Read `docs/iphone-app-plan.md`; §1 is mandatory. Implement only Milestone M<N> as defined in §4, meeting its "Done when" column. Do not implement later milestones. Anything that would run on Tina's iPhone or Pendant must be a build and a written step-by-step test script for Tina; do not run it. Open a PR with the §7 checklist answered; do not merge it.

---

## 7. Safety checklist (every PR)

- [ ] No destructive opcode or command is present (the source-scan test passes).
- [ ] An ACK can be sent only through `AckBoundary`, and in this milestone it is compiled out or enabled as the plan says.
- [ ] The boundary requires the second-copy condition of rule 3 (a receipt in receipt mode, or an aged verified phone copy under Keeper's approved policy) and, from M4, a libopus decode. The pass list is unchanged, or each change cites M3 evidence and Tina's approval.
- [ ] Raw page bytes are archived before any decode-dependent step.
- [ ] No network APIs are linked; no runtime model download; no analytics or crash SDK.
- [ ] Every new dependency is listed with its license in `NOTICE`, and Tina has approved it.
- [ ] Only synthetic fixtures; no real audio, transcripts or personal data.
- [ ] Every new protocol constant cites a pinned source line, or is marked `// UNVERIFIED` with a fail-safe test.
- [ ] Files get their protection class when they are created, and the capture path never reopens a file it has closed.
- [ ] After a kill at any point the archive reopens with no manual step, and recovery deleted and overwrote nothing.
- [ ] When protected data is unavailable the app pauses and records no fault. A full disk is tested.
- [ ] Nothing removes, forgets or re-pairs the accessory.
- [ ] Nothing in the PR asks Codex or CI to touch a device, and the PR was not merged by Codex.

---

## 8. Claude's final review on the Mac

1. **Environment:** record the Mac model, macOS, Xcode, iPhone model and iOS version, and confirm the Xcode version supports Tina's iOS.
2. **Build:** a clean build; `swift test` for `PendantCore`; `xcodebuild test` for the app; zero warnings in the protocol, ledger and BLE code.
3. **Static audits:**
   - forbidden opcodes and strings, including `removeAccessory`;
   - every call site of `ack`;
   - linked frameworks: no networking;
   - `Info.plist`: only the needed background modes (`bluetooth-central`, plus `processing` for transcription), the Bluetooth usage string, the AccessorySetupKit keys from M5 on;
   - entitlements;
   - the file-protection class actually on the files, read from the device;
   - the dependency list and its licenses;
   - bundled model files hashed and pinned.
4. **Behaviour on synthetic data:** replay the synthetic BLE page stream through the capture pipeline, with kills at every stage. The app must always reopen unaided, and the boundary must never pass an unverified page.
5. **On-device steps:** only those Tina approved for the current milestone, run by Tina from the written script. Claude reads the logs.
6. **Round trip:** export a synthetic day from the phone and run `archive_verify.py scan` on the PC. The scan must pass. In receipt mode, also import the receipt and confirm the boundary moves only as far as the receipt covers.
7. **Report:** a written verdict per milestone gate, each item pass / fail / unknown, with evidence. A failed safety gate can't be outweighed by other scores.

---

## 9. Decisions only Tina can make

| Decision already acted on | Evidence and limits |
|---|---|
| Use the Mac and the existing iPhone for development and trials | [E] M1 used macOS 26.6.2, Xcode 26.6 and an iPhone 16 Pro on iOS 27.3. The exact Mac model remains [U]. [M1 results](https://github.com/tinatsntx/pendant/pull/4) |
| Sign and install the trial builds locally | [E] Signed M1 Debug and Provisioning builds and the signed M2 probe ran on the iPhone. The record establishes the trial signing route. The team type and long-term choice remain [U]. [M1 results](https://github.com/tinatsntx/pendant/pull/4), [M2 report](https://github.com/tinatsntx/pendant/blob/24bcff5d8c5a3736dc5bfb9029dbc7dd3f163d4c/docs/m2-protocol-review.md) |
| Proceed with the M2 read-only probe through the existing pairing | [E] The runbook requires Tina's approval and in-app confirmation. The signed probe records two completed runs on Nov 20. [U] The original approval message and the nature of the first iOS prompt. [M2 runbook](https://github.com/tinatsntx/pendant/blob/24bcff5d8c5a3736dc5bfb9029dbc7dd3f163d4c/ios/PendantProbe/README.md), [M2 report](https://github.com/tinatsntx/pendant/blob/24bcff5d8c5a3736dc5bfb9029dbc7dd3f163d4c/docs/m2-protocol-review.md) |
| Keep the pairing and run M3 with Limitless closed | [E] #5 records the operator-approved Nov 20 trials with the existing pairing and the official app closed. The transition did not require a reset. The ongoing isolation method remains [U]. [M3 results](https://github.com/tinatsntx/pendant/pull/5) |

| Decision | Needed by |
|---|---|
| [U] Confirm account access and archive completeness, including two recoverable copies of the final top-up | Before the applicable service cutoff (§0.1) |
| [U] Whether to keep recording after the final sync when a future official recovery may be unavailable | Before the final sync |
| [U] Whether to keep the current signing route or choose a different long-term team, and how renewal will work | Before M5 reliability tests |
| [U] File-protection class for the production archive (§3.2) | Before the M4 candidate is validated |
| [U] Approve the reviewed M2 and M3 merges, and each additional physical run | Before the relevant merge or run |
| [U] How to keep Limitless from connecting during later trials, using a reversible step | Before the next paired trial |
| [U] What action to take if encrypted pages appear (§4) | If observed, while official recovery remains available |
| [U] Approve the cable receipt workflow and its independent destination (§3.3) | Before receipt mode is used. Not needed for Keeper's approved policy |
| [U] Which verified non-audio page classes may pass (§3.4) | Before any such class is used in M4 |
| [U] Approve the clean-window procedure | Before the M4 trial |
| 2026-12-02, Tina approved Keeper’s Phone copy + iCloud Backup policy under rule 3. Automatic freeing defaults on after the supervised trial passes. | M4, decided |
| [U] Approve AccessorySetupKit migration on the existing bond | M5 |
| [U] When to warn about storage pressure, and how to handle a missing receipt in receipt mode while ACK is blocked | M5 |
| [U] Daily continuity trial length, same-day versus overnight transcripts, and daily audio volume | M5–M6 scope |
| 2026-12-02, Tina approved inclusion of the raw archive and ledger in encrypted iCloud device backup. | Backup decided |
| 2026-12-02 — Tina selected iCloud Drive for recordings older than 30 days (adjustable from 7 to 365). After verified upload and a durable receipt, the phone releases the raw page. The Drive document then holds the original and device backups no longer contain that local raw file. | M6 |
| [U] Whether to enforce the review gate with GitHub branch protection | Optional |

---

## 10. Risks specific to an agent-built app

| Risk | Mitigation |
|---|---|
| Codex invents or misremembers a protocol detail | Citation rule (§1.7), golden fixtures, fail-safe `// UNVERIFIED` handling, Claude's line-by-line protocol review |
| Codex copies Omi's watermark ACK | The AckBoundary tests would fail |
| Codex pulls in a convenient dependency that phones home | Dependency allowlist, network-linkage test, `NOTICE` review |
| A "helpful" device test run by an agent | Rule 1; device steps exist only as scripts for Tina |
| Code merged without review | Rule 9: Codex does not merge; an exception leaves a post-merge item that blocks the next dependent milestone |
| Safe-on-a-PC design that cannot run on a phone, as in M0 | Rules 11 and 12; M1's on-device storage tests come before any Pendant contact |
| The iPhone loses its half of the bond, forcing a factory reset | Rule 10; classic CoreBluetooth first, AccessorySetupKit only by migration (§3.5); Tina never taps "Forget This Device" |
| The Limitless app drains the Pendant after the cutoff | Behavior is [U]. Keep the existing pairing and use a reversible isolation step Tina approves (§9) |
| Cumulative ACK includes older unverified pages | Require a clean oldest-to-boundary window and the second-copy condition for that whole range (§3.3, §4.1) |
| In receipt mode, exports lapse, the Pendant fills and stops recording | Keep ACK blocked. Use fullness and receipt-age alerts; Tina decides thresholds and response (§9) |
| Page length turns out short, so a day makes far more files than assumed | Measure sustained page rates before deciding file packing for daily use in M5 |
| Scope creep: features before reliability | Strict milestone order; later milestones are not implemented early |
| Signing lapses and the app stops launching | M1 proved a signed trial build. M5 checks the chosen signing route, renewal and recovery after interruption |
| A toolchain change breaks device support | M1 proved Xcode 26.6 on macOS 26.6.2 with iOS 27.3. Recheck compatibility when upgrading |

---

## 11. What changed in revision 2

### December 2 update

1. Scoped every cable-receipt requirement to PC-receipt mode (§3.3, §3.4, §4, §7 to §10), following Codex's review of this PR. Keeper runs under the Phone copy + iCloud Backup policy Tina approved on 2026-12-02 (rule 3), which needs no receipt. For Keeper this supersedes the receipt requirement in item 4 of the December 1 refresh.

### December 1 refresh

1. Added the M0–M3 merge and trial evidence, including the M2/M3 stack, the tested physical builds, and the later synthetic M3 result (§0, §4, §5).
2. Recorded the hardware, signing and owner-operated trials alongside decisions still open (§2, §9).
3. Replaced the November archive targets with a dated December timeline. The public support horizon and the reported account-specific date both remain visible (§0.1).
4. Added the M4 clean-window blocker and the order of work for M4–M6. The trial still requires an independent receipt, positive decode evidence and Tina's explicit approval (§4.1–§4.2).

### November 17 revision

The original revision introduced the following changes. Its November archive targets and then-open status are superseded by the December refresh.

1. **Phase 0 moved to the front** (§0, §0.1). The Nov 5–6 dates have passed and the archive is still unverified, with the cutoff 14 days away. Codex is right that no public page confirms Dec 1; the plan keeps Tina's email as the working date.
2. **New milestone M0.1 and rules 11 and 12** (§2.1, §3.1). Codex flagged the stale writer lock and the locked-file problem. Reading the code showed the problem is wider: on a locked phone the first page fails, and any kill locks the archive for good. Recovery is now specified, and tested with real process kills.
3. **File protection reconsidered** (§3.2). The 10-30 plan named `completeUnlessOpen` as settled. It rules out overnight transcription and background recovery, so the default class is now the recommendation, and Tina's decision.
4. **The second copy is defined** (§3.3). Codex asked where the iPhone can verify a copy that survives losing the phone. The answer is an export receipt from the PC, which applies the two-copy rule already agreed.
5. **A way for non-audio pages to pass** (§3.4). M0 implemented a stricter rule than the one agreed, and it would stop ACK at the first odd page.
6. **Stronger evidence before ACK** (rule 3, M3, M4). As Codex proposed: a real libopus decode, a census of real pages, and the framing disagreement settled on real pages.
7. **The probe uses classic CoreBluetooth; AccessorySetupKit moves to M5 by migration** (§3.5, rule 10). Codex noted Apple's migration path. Apple documents it for an app that already manages the accessory, so our app has to reach that position first, and the picker's effect on an existing bond is unknown.
8. **M1 gained on-device storage tests that need no Pendant**, so the risks that can be settled early are settled before any device contact.
9. **Corrections to the facts table** (§2): the TN3115 rows, the free-signing limits, the Xcode versions, and Omi's contradictory page-length constants.
10. **Rule 9 now says Codex does not merge**, and records how an exception is handled.
