# Pendant Keeper: iPhone App Build Plan (Codex builds, Claude reviews)

Revision 2, prepared 2026-11-17 by Claude for Tina. It replaces the 2026-10-30 version. §11 lists what changed and why.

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

## 0. Where things stand on 2026-11-17

- **M0 is merged.** `PendantCore` is on `main` at `e893dc9` (PR #1). The CI check passed; Codex reports 24 tests. Tina had it merged before Claude's review, as a one-time exception. I have since read all of the M0 source. Nothing in it can encode an ACK or a destructive command, and nothing links a network library. Its storage layer would stop working on an iPhone, for the reasons in §2.1; fixing that is the new milestone **M0.1**. The line-by-line check of M0's protocol citations against the pinned Omi and pendant-cli files is still owed, and is due before M2.
- **Phase 0, the archive, is not verified, and it is the only work with a deadline.** Tina's email of 2026-10-01 gives 2026-12-01 as the end of service, which is 14 days away. The export downloads that were blocked on 10-30 had links expiring about Nov 5–6. On 11-17 neither folder the README uses (`C:\Users\mstin\LimitlessArchive`, `C:\Users\mstin\pendant-reports`) existed on this PC. I checked folder names only and searched no further, so an archive may exist somewhere else.
- **Still unknown:** the Mac model and macOS version, the iPhone model and iOS version, and the signing choice.

**Order of work**
1. Phase 0 (§0.1). Tina's time goes here first.
2. M0.1 and the M0 protocol review. Neither needs a Mac or a device, so both can run now.
3. M1, once the Mac and iPhone facts are known.
4. Nothing touches the Pendant until Phase 0 is verified.

**There is no need to rush a device test in before the cutoff.** The cutoff ends the cloud, so only the exports depend on it. After a verified final sync nothing irreplaceable is on the Pendant, and the risk that our app and the official app interfere with each other goes down once the official app has nothing to upload to. What the cutoff does take away is the official app as a fallback, which is why the final sync and the decision in §0.1 step 4 matter.

### 0.1 Before the service ends (Tina: exports and look-only checks)

1. **Export everything again and verify it.** Request each month through the in-app export with audio included, and run `api_export.py` alongside it. Verify each download with `archive_verify.py scan`. Copy to two encrypted drives that are not the C: drive, and run `check-copy` on each. Aim to have every month verified by **Nov 24**.
2. **Final sync and top-up on Nov 28–29.** Confirm the Limitless app shows nothing waiting, then run the API export with `--recheck-empty --settle-hours 0` and verify it. Treat **Nov 30** as the last day anything works, because the email does not state a time zone.
3. **Record what only the official app and the iPhone can show**, by screenshot:
   - the Pendant firmware version in the Limitless app;
   - where the Pendant and the Limitless app appear in iPhone Settings: in Bluetooth's device list, under Privacy & Security → Bluetooth, or in an Accessories list. This shows how the Limitless app paired, which decides how our probe should connect (§3.5).
4. **Decide what happens to recordings after the final sync** (§9). Anything recorded after it exists only on the Pendant. If the Pendant encrypts to a Limitless key [U], that audio may never be readable by anyone.
5. **Do not** tap "Forget This Device" for the Pendant, uninstall the Limitless app, or reset the Pendant. Any of these can force a factory reset later (rule 10).

### 0.2 The one-paragraph version

`PendantCore` is a small Swift package with no Apple-only code and no network access. It holds the Pendant protocol encoder and decoder, a raw-page archive, a ledger, and the **contiguous-verified ACK boundary**: an acknowledgment, which frees the Pendant's copy of the audio, is allowed only up to the highest page below which every page has been saved, verified and copied off the phone. Its first version is merged. M0.1 makes its storage survive what an iPhone does to apps: kills, locks and restarts. Codex then wraps it in a SwiftUI app. The **first device build is a probe that writes nothing**, checking whether the app can reach the Pendant through the iPhone's **existing** pairing, which might avoid a reset entirely. Downloading, deleting, background reliability, transcription and search come one gated milestone at a time, each tested with synthetic speech. Claude reviews every PR and does the final build, test and audit on the Mac.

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
     - it has **second-copy evidence** (§3.3);
     - from M4 on, its audio **decoded with libopus without error**.
   - Gaps, failed decodes, pages that look encrypted and unknown pages all **block** the boundary. A page with no audio blocks it too, unless its class is on the approved pass list (§3.4). That list is empty until Tina approves entries on M3 evidence.
   - Until Milestone 4, sending an ACK is also disabled at compile time.
4. **No network, ever.**
   - No analytics, crash reporting, telemetry, accounts or cloud speech-to-text.
   - No runtime model downloads: WhisperKit must be configured with `download: false`, a bundled `modelFolder` and a local tokenizer [E WhisperKit downloads from Hugging Face by default].
   - A test fails the build if `URLSession`, `Network.framework` or any HTTP client is linked into the app target.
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
| End of service | [E] Tina reports an email from Limitless dated 2026-10-01 giving 2026-12-01; I have not seen it, and the time zone is unknown. [E] Public pages still say support continues "throughout 2026". A web search on 11-17 found no public page naming Dec 1. Plan to Nov 30 |
| After the cutoff | [U] What the Limitless app does once its service is gone. If it still connects, it might download and ACK pages into an app that can no longer upload them. Observe before M3 |
| BLE service / write / notify | [E] `632de001` / `632de002` / `632de003` `-604c-446b-a80f-7963e950f3fb`, plus the standard Battery (0x180F) and Device Information services |
| Framing | [E] Protobuf wrapper `{1 index, 2 seq, 3 num_frags, 4 payload}`, reassembled by index and sequence. Commands carry `RequestData` in field 30. Omi's Swift encoder: `app/ios/Runner/Limitless/LimitlessProtocol.swift:86-126` |
| Non-deleting commands | [E] SetCurrentTime = 6, DownloadFlashPages = 8 `{1: batch, 2: realtime}`, GetDeviceStatus = 21 (oldest/newest page, free/total pages). **6 and 8 still change device state** (clock, mode), so they are "non-deleting", not "read-only" |
| Storage page | [E] A storage buffer carries session (2) and index (5) fields (`LimitlessProtocol.swift:228-229`). The two codebases disagree on the audio subfields: Omi finds frames by their first byte (`:426`), pendant-cli uses explicit fields 4/5. **Raw pages must be archived, not just the extracted frames.** [U] Which framing real pages follow |
| Page length | [U] Omi's two constants contradict each other: `framesPerFlashPage = 8` and `secondsPerFlashPage = 1.4` (`app/lib/services/wals/wal.dart:13-14`, read 11-17), yet 8 frames of 20 ms is 0.16 s. Nothing may depend on page length until M3 measures it. It decides how many files a day of audio makes |
| Audio | [E] Opus, 16 kHz mono, 20 ms frames. M0 checks only that a packet's first byte looks like such a frame; no decoder has run |
| Bonding | [E] Required; the Pendant keeps **one bond at a time**. A new host needs the bond cleared on the Pendant, and pendant-cli documents only a factory reset for that. [I] The iPhone's bond is held by the system, not by one app, so a second app on the **same iPhone** might use it with no reset. Untested; this is M2's question |
| AccessorySetupKit (ASK) | [E, read 11-17] An ASK app gets no Bluetooth permission prompt, and its `CBCentralManager` reports powered-on only when the app has paired accessories and returns only those in scans. The picker finds accessories by service UUID or company ID in their advertisement. Apple documents a one-time migration for an accessory the app already manages through CoreBluetooth, using the peripheral's identifier; a `CBCentralManager` must not be created before that migration finishes. [U] Whether an accessory bonded through another developer's app can be added by picker or migration; what removing an ASK accessory does to the bond. See §3.5 |
| iOS background | [E, read 11-17] TN3115 (updated 2025-09-15 for iOS 26): an app is relaunched "if and only if" it is waiting on a specific Bluetooth event that then occurs. Relaunched after: removal from memory, a crash, a restart (with a passcode, not until the first unlock). Not relaunched after: a force-quit, or Bluetooth switched off in Settings. Relaunched after a Control Center Bluetooth toggle, but from iOS 26 only for ASK apps. The force-quit row also cites that ASK note without explaining it [U]. No timing guarantee |
| Files while locked | [E, read 11-17] `completeUnlessOpen`: a file can be created while locked, but once closed it cannot be opened again until unlock; a file opened while unlocked stays usable. `completeUntilFirstUserAuthentication` (the iOS default): usable any time after the first unlock following a restart. The 10-30 plan named the first class without working through what it forbids. See §3.2 |
| Durable writes on Apple systems | [I, from Apple's fsync man page, not re-read] `fsync` does not force data onto the flash; `F_FULLFSYNC` does. M0 uses `fsync` only |
| Signing | [E, read 11-17] Free account: 10 App IDs and 3 devices, each expiring after 7 days; 3 apps per device; profiles expire 7 days after issue. "More advanced app capabilities" need the paid program. [U] Whether the `bluetooth-central` background mode and the ASK keys work on a free team; M1 tests it |
| Xcode | [E, read 11-17] Xcode 27.0–27.2 need macOS Tahoe 26.6+ and install on devices with iOS 17+. Xcode 26.4–26.6 need macOS Tahoe 26.2+. Xcode 26.3 runs on macOS Sequoia 15.6+. The 26.x versions list "iOS 15 or later". [U] Whether a 26.x Xcode can install on an iPhone running iOS 27; Tina's Mac, macOS and iOS versions |
| Encryption | [U] Pending pages may be encrypted to a Limitless key. Preserve them through the official sync before any transition. If M3 finds encrypted pages, see §4 |
| Pendant firmware | [U] pendant-cli was tested only on v1.1.20 |

**Minimum iOS target:** iOS 18, because AccessorySetupKit requires it. [U] If Tina's iPhone is older, Milestone 1 must say so before going further.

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
  receipts/<range>.json           second-copy evidence imported from the PC (§3.3)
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

**Recommendation: the default class (`completeUntilFirstUserAuthentication`) for the archive.** The design then has one behaviour instead of two, and overnight transcription stays possible. M0.1 makes the class a single setting and makes the write path correct for either. M1's locked-phone test runs under both, so Tina decides on measurements (§9). If recordings may include material with its own handling rules, such as work conversations, that weighs toward the stricter class and its costs.

### 3.3 What counts as the second copy

The agreed rule is that a page can be ACKed only when it is verified on two copies (round-2 response, §2.1). With no network (rule 4), the only second copy that survives losing the phone is one that has left the phone by cable.

- **Export receipt.** Tina exports a range to the PC over the cable, one file per day. `archive_verify.py` scans it with a full decode, copies it to the second drive, checks the copy, and writes a small receipt: the scope, the first and last index, and one hash computed over the per-page hashes. Tina copies the receipt back to the phone. The app recomputes that hash from its own ledger, and if it matches, those pages have second-copy evidence.
- **The boundary** is the highest contiguous index that is verified on the phone **and** covered by a receipt.
- **The Pendant is the slack.** It holds about 35 hours of speech [E help page], so an export is needed every few days, not every day. The app shows how full the Pendant is and how long since the last receipt, and alerts below a free-page threshold. It never ACKs without a receipt by itself.

The alternative is phone-only ACK: after an ACK the phone holds the only copy, and losing the phone loses everything since the last export. I recommend receipts. They are the rule already agreed, and they cost a cable export every few days. Tina decides before M4 (§9). The receipt support in `archive_verify.py` is PC-side work for Claude's side, due before M4.

### 3.4 Pages that are not audio

M0 passes only pages classed as audio. The agreed rule let other pages pass once they were preserved and classified. Without that, one odd page stops ACK forever (finding 6).

- M3 produces a census of every page class seen on the real device, with counts and examples, from a synthetic recording.
- A class joins the pass list only through a reviewed code change that names the class, cites the M3 evidence and records Tina's approval. A pass-listed page still needs its raw bytes verified on both copies.
- Never on the pass list: a page that looks encrypted, a malformed page, or a gap.
- If such a page turns up in daily use, the app stops ACKing, says which page and why, and keeps downloading and archiving the pages above it.

### 3.5 How the app reaches the Pendant

- **M2 to M4 use classic CoreBluetooth, with no AccessorySetupKit.** The app asks for the ordinary Bluetooth permission and finds the Pendant with `retrieveConnectedPeripherals(withServices:)`, which can return peripherals that other apps have connected [I, Apple's reference, not re-read], or with a short scan. Nothing about the system's pairing record changes.
- **AccessorySetupKit comes at M5, by migration.** Apple's documented route for an app that already manages an accessory through CoreBluetooth is a one-time migration using the peripheral's identifier [E]. It is M5's first step and needs its own approval, because it is the first step that changes how iOS records the accessory.
- **Why not AccessorySetupKit first.** An ASK app can see only accessories added through its picker [E]. The picker finds accessories by their advertisement [E], and whether a Pendant that is already connected to this phone advertises at all is [U]. What the picker's pairing step does to an existing bond is [U], and so is what removing an ASK accessory does to it. With one bond and a factory reset as the only documented way back, those unknowns should not be the first thing tried.
- **The cost of waiting.** From iOS 26, a non-ASK app is not relaunched after a Control Center Bluetooth toggle [E TN3115]. That matters for all-day use (M5). It does not matter for M2–M4, which Tina runs with the app open.

---

## 4. Milestones and gates

Each milestone ends with a PR that Claude reviews.

| # | Milestone | Needs | Done when (acceptance tests) | Stop if |
|---|---|---|---|---|
| **M0** ✔ | `PendantCore` package and tests | Done | Merged at `e893dc9`. Protocol-citation review still owed (before M2) | n/a |
| **M0.1** | Storage that survives a phone (findings 1–6 and 8) | **Nothing.** Linux CI; no Mac | §3.1–§3.4 implemented in `PendantCore`. **Real-kill test:** a child process captures synthetic pages and is killed with SIGKILL at random points, 1,000 times; every reopen succeeds with no manual step, no verified page is lost, and the boundary never passes an unverified page. **Cannot-reopen test:** with reopening closed files made to fail, capture of new pages continues and everything else pauses without a fault. **Scale test:** 1,000,000 ledger entries with bounded memory. Second-copy evidence accepts a backup folder or receipts, and with neither the boundary is blocked with a stated reason. The pass list exists and is empty. ACK is still compiled out | Any recovery path deletes or overwrites bytes |
| **M1** | iOS app shell, plus storage tests on the iPhone with no Pendant | Mac on; signing chosen; iPhone model and iOS version known; M0.1 merged | `xcodebuild test` is green. The app launches on Tina's iPhone with BLE code present but **inactive**. The network-linkage test passes. Three tests with synthetic pages and no Bluetooth: **(a) locked phone**, under each protection class: capture runs past the moment iOS reports protected data unavailable, and each step's result is recorded; behaviour matches §3.2 and nothing faults. **(b) kill:** force-quit and Xcode-stop mid-capture, ten times; the app reopens its archive unaided and the exported archive passes `archive_verify.py scan` on the PC. **(c) provisioning:** whether a build with the `bluetooth-central` background mode installs under free signing | iOS older than 18, or no Xcode that both runs on her Mac and supports her iOS |
| **M2** | **Probe build (test T-C)**: is there a reset-free route? | Phase 0 verified, with two off-drive copies; the last official sync showed nothing pending; the M0 protocol review is done; Tina's explicit approval | A separate build: classic CoreBluetooth only, no ASK keys, download and ACK **compiled out**. It looks for the Pendant among already-connected peripherals, then scans for up to 30 s. It reads Battery and Device Information, logs the firmware version, the service list and the advertisement contents if seen, then disconnects. It writes to no characteristic. Optionally, with a second approval and the Limitless app not running, it sends GetDeviceStatus (21) once. The result is written up: works / doesn't / partly | A pairing request appears (cancel it: iOS is trying to make a new bond). The connection disrupts the official app. Anything unexpected. Stop and report |
| **M3** | Non-deleting download (test T-D) | M2 result plus Tina's transition decision. If M2 failed, this is where the reset question arises: **Tina decides**, after preservation. The Limitless app is kept from connecting by a reversible step Tina approves | Synthetic speech recorded offline. Two downloads **without ACK** give identical raw-page hashes. Killing the app mid-download, five times, loses zero pages; the archive reopens unaided and the exported archive passes the verifier. **Decode:** every extracted packet decodes with libopus without error; the exported Ogg passes a full decode on the PC; decoded length equals frames × 20 ms; Tina hears the script. **Census:** counts of every page class; which framing real pages follow; frames per page, seconds per page, pages and bytes per hour; download speed; what session and index do across a reconnect | The second download is missing pages (downloading itself destroys data). Any page is encrypted. Pages match neither framing. Stop, measure, report |
| **M4** | Gated ACK (test T-E) | M3 passed; the second-copy rule chosen and built (§3.3); the pass list approved (§3.4); eligibility requires a libopus decode; Tina approves enabling ACK | Synthetic pages only, phone unlocked. The whole range is re-verified immediately before sending. The first ACK covers a short range. Free pages go up by the expected amount. Pages above the boundary are still delivered; nothing below it is redelivered. Five cycles, including one with the receipt withheld, where the boundary must not move | Any ACK covers a page that is unverified or has no receipt. Free pages change by an unexpected amount |
| **M5** | All-day reliability | M4; approval for the AccessorySetupKit migration | First the one-time ASK migration, confirming the connection still works and no pairing request appears. Then Iris's matrix: 1 h, then 8 h locked-phone runs; 5 range-loss and reconnect cycles; force-quit, restart, Control Center and Airplane Mode cases (TN3115); full disk; low battery. Capture pauses and resumes across lock and unlock with no fault. Thirty days of synthetic pages on the phone: launch time, memory and boundary time measured, and raw-page packing decided from M3's page length. Storage-pressure alerts fire. With free signing, an expired profile loses nothing. Every gap is accounted for. Battery is measured and reported, **not promised** | Silent loss, or unexplained gaps. The migration asks to pair |
| **M6** | Transcribe, search, export | M5 | WhisperKit with a bundled model, run while charging. With the stricter protection class, transcription runs only while the phone is unlocked. Word error rate on the synthetic script is reported. Search returns a known phrase and jumps to within ±2 s of it. A day exported to the PC passes `archive_verify.py scan` | Thermal or battery cost is unacceptable, or any network access is detected |

**If M3 finds encrypted pages.** Our app cannot read them, and rule 2 forbids the one command known to change the Pendant's key. The choices then are a factory reset, which probably clears the key [U] and wipes the Pendant, or a separately reviewed exception to rule 2 that sets a key Tina owns. Neither happens without a new written proposal and Tina's decision.

**Daily-use claim:** only after N consecutive days with page continuity of at least 99.9%, zero unverified ACKs, and every receipt passing the verifier. Tina chooses N.

---

## 5. How Codex and Claude work together

- **Repository:** `tinatsntx/pendant` (private), under `ios/`. One branch per milestone (`ios/m0.1-storage`, `ios/m1-shell`, …). Codex opens a PR per milestone and does not merge it.
- **The review gate** is rule 9. M0 went in under the exception, so one post-merge item is open: Claude's check of M0's protocol citations against the pinned sources, due before M2.
- **CI:** the GitHub Actions workflow runs `swift test` and the API checks on Linux for `PendantCore`. Private repositories get a limited free allowance of Actions minutes. iOS builds run on the Mac, not in CI, unless Tina later chooses a hosted macOS runner (a cost category).
- **Claude's review of each PR** can be done from Windows: it is a code read, plus running the tests if Swift is available.
- **The final review on the Mac** (§8) adds the build, on-device synthetic tests and the audits that need Xcode.
- **Codex's limits:** it has no device access. Tina runs device steps from a short script written for that milestone on Claude's side.

---

## 6. Copy-ready Codex prompts

### Prompt for M0.1 (can start now)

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

### Prompt for M1 (needs the Mac facts and the signing choice)

> Continue in `tinatsntx/pendant`, branch `ios/m1-shell` from `main`, after M0.1 is merged. Read `docs/iphone-app-plan.md`; §1 is mandatory. Implement only Milestone M1 as §4 defines it: the SwiftUI app shell with BLE code present but inactive, the network-linkage test, and the three on-device storage tests (locked phone under each protection class, kill, provisioning) driven by synthetic pages with no Bluetooth. Each on-device test is a build plus a written step-by-step script for Tina, and writes its results to a file she can export. Do not run anything on a device. Do not add AccessorySetupKit keys. Open a PR with the §7 checklist answered; do not merge it.

### Template for later milestones

> Continue in `tinatsntx/pendant`, branch `ios/m<N>-<name>`, from `main`. Read `docs/iphone-app-plan.md`; §1 is mandatory. Implement only Milestone M<N> as defined in §4, meeting its "Done when" column. Do not implement later milestones. Anything that would run on Tina's iPhone or Pendant must be a build and a written step-by-step test script for Tina; do not run it. Open a PR with the §7 checklist answered; do not merge it.

---

## 7. Safety checklist (every PR)

- [ ] No destructive opcode or command is present (the source-scan test passes).
- [ ] An ACK can be sent only through `AckBoundary`, and in this milestone it is compiled out or enabled as the plan says.
- [ ] The boundary requires second-copy evidence and, from M4, a libopus decode. The pass list is unchanged, or each change cites M3 evidence and Tina's approval.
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
6. **Round trip:** export a synthetic day from the phone, run `archive_verify.py scan` on the PC, and import the receipt. The scan must pass and the boundary must move only as far as the receipt covers.
7. **Report:** a written verdict per milestone gate, each item pass / fail / unknown, with evidence. A failed safety gate can't be outweighed by other scores.

---

## 9. Decisions only Tina can make

| Decision | Needed by |
|---|---|
| Finish Phase 0: every month exported again, verified, and on two encrypted drives off the C: drive | **Nov 24**; final sync and top-up **Nov 28–29** |
| After the final sync: stop recording until M3 passes, or keep recording and accept that the audio may be unreadable if the Pendant encrypts | Before the final sync |
| Mac model and macOS version; iPhone model and iOS version | M1 |
| Signing: start free and let M1's provisioning test show whether the paid program is needed, or pay now | M1 |
| File-protection class for the archive (§3.2); I recommend the default class | M1, after the locked-phone test |
| Approve the M2 probe | M2 |
| How the Limitless app is kept from connecting during M3 and later: force-quitting it, or switching off its Bluetooth permission. Both are reversible | M3 |
| Transition decision if M2 fails: reset or not | M3 |
| What to do if pages are encrypted (§4) | Only if M3 finds it |
| Second-copy rule (§3.3); I recommend receipts | Before M4 |
| Which non-audio page classes may pass the boundary (§3.4) | M4 |
| Approve enabling ACK | M4 |
| Approve the AccessorySetupKit migration | M5 |
| When the Pendant is nearly full and no receipt exists: stop recording, or allow a phone-only ACK | M5 |
| Does she need transcripts the same day, or is overnight processing enough? How many hours a day? | M5–M6 scope |
| Retention period for raw audio; whether iPhone backups include the archive (an iCloud backup is a cloud copy) | M6 |
| Whether GitHub should enforce the review gate with branch protection, which may need a paid plan on a private repository | Optional |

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
| The Limitless app drains the Pendant after the cutoff | Observe first; a reversible block chosen at M3 |
| Exports lapse, the Pendant fills and stops recording | Fullness and receipt age on the status screen; alert threshold; Tina's stated choice for that case (§9) |
| Page length turns out short, so a day makes far more files than assumed | M3 measures it; M5 decides packing before daily use |
| Scope creep: features before reliability | Strict milestone order; later milestones are not implemented early |
| Signing lapses (7-day free profiles) and the app stops launching | Choose signing at M1; unACKed data stays on the Pendant; M5 tests an expired profile |
| The Mac can't run a suitable Xcode | Found at M1; fallback is the Windows drain-station path in `pendant-plan.md` |

---

## 11. What changed in revision 2

Three of these came from Codex's review after the merge; I checked each against the code and Apple's pages before adopting it.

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
