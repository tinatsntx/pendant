# Pendant Keeper: iPhone App Build Plan (Codex builds, Claude reviews)

Prepared 2026-10-30 by Claude for Tina.

**Roles**
- **Codex** writes the code, using its iOS skills and plugins. I haven't verified those; Tina reports that Codex has them.
- **Tina** approves every step that touches a device or her account.
- **Claude** reviews each pull request, plus a final review on Tina's Mac.

This plan authorizes nothing by itself. Every milestone that touches the Pendant, the iPhone, the Limitless account, signing or spending needs Tina's explicit approval when the time comes.

Evidence labels used below:
- **[E]** a primary source was read (pinned revision or URL in `pendant-plan.md` and `claude-response-to-iris-round2.md`);
- **[I]** inference;
- **[U]** unknown, must be measured.

---

## 0. The one-paragraph version

Codex first builds **`PendantCore`**, a small Swift package with no Apple-only code and no network access. It holds:
- the Pendant protocol encoder and decoder;
- a raw-page archive;
- a crash-safe ledger;
- the **contiguous-verified ACK boundary**: an acknowledgment, which frees the Pendant's copy of the audio, is allowed only up to the highest page below which every page has been saved and verified.

All of it is tested on synthetic data **without a Mac or a Pendant**, so this work can start today. When the Mac is on, Codex wraps it in a SwiftUI app with CoreBluetooth and AccessorySetupKit. The **first device build is a read-only probe** that checks whether the app can talk to the Pendant through the iPhone's **existing** pairing, which might avoid a reset entirely. Downloading, deleting, background reliability, transcription and search come one gated milestone at a time, each with synthetic-speech tests. Claude reviews every PR and does the final build, test and audit on the Mac.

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
   - `AckBoundary` returns N only if **every** page from the device-reported oldest page through N is in the ledger, with **raw bytes saved, fsynced, re-read and hash-verified**.
   - Gaps, failed decodes, pages that look encrypted, pages with no audio and unknown pages all **block** the boundary.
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
8. **Never touch the Limitless app or account.** Never suggest uninstalling it. Never send the Limitless API's DELETE endpoints.
9. **Every PR includes the safety checklist from §7 with each box answered.** A PR that touches the protocol, the ledger or the BLE layer is not merged without Claude's review.

---

## 2. What we know and what we don't

| Topic | Status |
|---|---|
| BLE service / write / notify | [E] `632de001` / `632de002` / `632de003` `-604c-446b-a80f-7963e950f3fb`, plus the standard Battery (0x180F) and Device Information services |
| Framing | [E] Protobuf wrapper `{1 index, 2 seq, 3 num_frags, 4 payload}`, reassembled by index and sequence. Commands carry `RequestData` in field 30. Omi's Swift encoder: `app/ios/Runner/Limitless/LimitlessProtocol.swift:86-126` |
| Non-deleting commands | [E] SetCurrentTime = 6, DownloadFlashPages = 8 `{1: batch, 2: realtime}`, GetDeviceStatus = 21 (oldest/newest page, free/total pages). **6 and 8 still change device state** (clock, mode), so they are "non-deleting", not "read-only" |
| Storage page | [E] A storage buffer carries session (2) and index (5) fields (`LimitlessProtocol.swift:228-229`). Omi says 8 Opus frames per page, about 1.4 s (`wal.dart:12-13`). The frame-detection heuristic uses TOC bytes (`:426`), so **raw pages must be archived, not just the extracted frames** |
| Audio | [E] Opus, 16 kHz mono, 20 ms frames |
| Bonding | [E] Required; the Pendant keeps **one bond at a time**. A new host needs the bond cleared on the Pendant, and pendant-cli documents only a factory reset for that. [I] The iPhone's bond is held by the system, not by one app, so a second app on the **same iPhone** might use it with no reset. That is untested and is Milestone 2's question |
| Encryption | [U] Pending pages may be encrypted to a Limitless key. Preserve them through the official sync before any transition |
| iOS background | [E] TN3115 (2025-09-15): relaunch only if the app is waiting on a Bluetooth event that then happens. From iOS 26, only AccessorySetupKit apps are relaunched after the cases in note 5 (force-quit, Control Center toggle, Airplane Mode). No timing guarantee |
| Files while locked | [E] Use `NSFileProtectionCompleteUnlessOpen` for capture files, not `Complete` |
| Signing | [E] Free account: 7-day expiry, 3 devices, 3 apps per device. Paid program: annual fee, one-year profiles, 90-day TestFlight builds. [U] Whether AccessorySetupKit and background BLE work on a free team |
| Xcode | [E] Xcode 27.x needs macOS Tahoe 26.6+ (device support iOS 17+). Xcode 26.0–26.3 need macOS Sequoia 15.6+. [U] Tina's Mac model, macOS version and iPhone iOS version |
| Pendant firmware | [U] pendant-cli was tested only on v1.1.20 |

**Minimum iOS target:** iOS 18, because AccessorySetupKit requires it. [U] If Tina's iPhone is older, Milestone 1 must say so before going further.

---

## 3. Architecture

```
ios/
├─ PendantCore/            Swift package. Pure Swift, Foundation only, no network.
│   ├─ Wire/               varint/protobuf subset, BLE fragment reassembly
│   ├─ Commands/           CommandPolicy enum: ONLY setTime, getStatus,
│   │                      downloadPages(batch:), ack(upTo:) - ack gated
│   ├─ Pages/              FlashPage decoder; raw-page + Opus-frame extraction
│   ├─ Ledger/             append-only, fsynced ledger scoped by
│   │                      device / session / sequence epoch
│   ├─ AckBoundary/        highest contiguous verified index; reasons it is blocked
│   ├─ Archive/            on-disk layout (below) + Ogg Opus writer
│   └─ Tests/              golden fixtures + synthetic page sequences
├─ PendantKeeper/          iOS app (SwiftUI)
│   ├─ BLE/                CoreBluetooth central, AccessorySetupKit, state
│   │                      restoration, ProbeMode (read-only build flag)
│   ├─ Capture/            BLE → ledger → archive pipeline, backpressure
│   ├─ Transcribe/         WhisperKit (bundled model) in BGProcessingTask
│   ├─ Search/             SQLite FTS5 over transcripts → audio offset
│   ├─ Export/             share-sheet export of a day / range
│   └─ UI/                 Status, Day timeline, Playback, Search, Settings
└─ NOTICE                  MIT attributions (Omi, pendant-cli), model licenses
```

**Archive layout.** This is the same shape `api_export.py` writes, so **`archive_verify.py` can verify app exports on the PC**:

```
archive/
  audio/YYYY-MM-DD/HHMMSS-<session>-<firstIndex>-<lastIndex>.ogg   playable audio
  raw/YYYY-MM-DD/<session>/<index>.page                            original page bytes
  ledger/ledger.jsonl                                              every page: index, session,
                                                                   epoch, sha256, verified, ackable
  transcripts/YYYY-MM-DD.md                                        daily Markdown (works with Obsidian)
```

**Capture pipeline**, which comes from Iris's design and the contiguous-ACK amendment:

1. Receive fragments and reassemble them.
2. Decode the page. Store the **raw bytes** whether or not the decode worked.
3. Write to a temporary file, fsync, rename into place, re-read, and compare hashes.
4. Commit the ledger entry, then fsync the ledger.
5. Mark the page verified. Recompute `AckBoundary`.
6. Only in builds where ACK is enabled, and only after Tina has approved Milestone 4: send `ack(upTo: boundary)` when the boundary has advanced by at least K pages.
7. On a full disk, a missing key or corrupt data, stop the download and show why. Never ACK in that state.

---

## 4. Milestones and gates

Each milestone ends with a PR that Claude reviews.

| # | Milestone | Needs | Done when (acceptance tests) | Stop if |
|---|---|---|---|---|
| **M0** | `PendantCore` package and tests | **Nothing.** Can start today on Windows or Linux CI; no Mac | All hard-rule tests pass. Golden fixtures decode. AckBoundary is correct on synthetic sequences: gaps, reordering, empty and failed decodes, encrypted-looking pages, replay, index wrap, a crash between write and ledger commit, an unavailable backup. A 10,000-page synthetic run gives zero ACKs past an unverified page | Any protocol detail has no source and no fail-safe |
| **M1** | iOS app shell builds and runs | Mac on; Tina picks free or paid signing; iPhone model and iOS version known | `xcodebuild test` is green. The app launches on Tina's iPhone with BLE code present but **inactive**. A network-linkage test passes | iOS older than 18, or Xcode can't target her iOS |
| **M2** | **Probe build (test T-C)**: is there a reset-free route? | Phase 0 complete (all months verified, two off-drive copies); the Limitless app's last sync shows nothing pending; Tina's explicit approval | A separate build with download and ACK **compiled out**. It finds the Pendant through the iPhone's existing pairing, reads Battery and Device Information, logs the firmware version, then disconnects. Optionally, with a second approval, it sends GetDeviceStatus (21) once. The result is written up: works / doesn't / partly | The connection disrupts the official app, or anything unexpected happens. Stop and report |
| **M3** | Non-deleting download (test T-D) | M2 result plus Tina's transition decision. If M2 failed, this is where the reset question arises: **Tina decides**, after preservation | Synthetic speech recorded offline. Two downloads **without ACK** give identical raw-page hashes. Killing the app mid-download loses zero pages. Audio decodes, or encryption is detected and reported | The second download is missing pages (downloading itself destroys data): stop, measure, report |
| **M4** | Gated ACK (test T-E) | M3 passed; Tina approves enabling ACK | Synthetic pages only. ACK up to the boundary. Free pages go up by the expected amount. Pages above the boundary are still delivered; nothing below it is redelivered | Any ACK covers a page that isn't verified |
| **M5** | All-day reliability | M4 | Iris's matrix: 1 h, then 8 h locked-phone runs; 5 range-loss and reconnect cycles; force-quit, reboot, Control Center and Airplane Mode cases under AccessorySetupKit (TN3115); full disk; low battery. Every gap is accounted for. Battery is measured and reported, **not promised** | Silent loss, or unexplained gaps |
| **M6** | Transcribe, search, export | M5 | WhisperKit with a bundled model, run while charging. Word error rate on the synthetic script is reported. Search returns a known phrase and jumps to within ±2 s of it. A day exported to the PC passes `archive_verify.py scan` | Thermal or battery cost is unacceptable, or any network access is detected |

The physical M3 results cover repeat downloads, playback and recovery after process termination. [M3 iPhone trial](m3-iphone-trial.md)

**Daily-use claim:** only after N consecutive days with page continuity of at least 99.9%, zero unverified ACKs, and a nightly export to the PC passing the verifier. Tina chooses N.

---

## 5. How Codex and Claude work together

- **Repository:** `tinatsntx/pendant` (private), under `ios/`. One branch per milestone (`ios/m0-core`, `ios/m1-shell`, …). Codex opens a PR per milestone; nothing merges to `main` without Claude's review.
- **CI (M0):** a GitHub Actions workflow running `swift test` on Linux for `PendantCore`. Private repositories get a limited free allowance of Actions minutes, so this is a small cost to keep in mind. iOS builds run on the Mac, not in CI, unless Tina later chooses a hosted macOS runner (a cost category).
- **Claude's review of each PR** can be done from Windows: it is a code read, plus running the M0 tests if Swift is available.
- **The final review on the Mac** (§8) adds the build, on-device synthetic tests and the audits that need Xcode.
- **Codex's limits:** it has no device access. Tina runs device steps from a short script Claude writes for that milestone.

---

## 6. Copy-ready Codex prompts

### Prompt for M0 (can start now)

> You are building `PendantCore`, a pure-Swift package (Foundation only, Swift 6, SwiftPM) under `ios/PendantCore` in the private repo `tinatsntx/pendant`. Work on branch `ios/m0-core` and open a PR when done. Read `docs/iphone-app-plan.md` §1–§4 first; the hard rules in §1 are mandatory.
>
> Implement:
> 1. a varint/protobuf subset and BLE fragment reassembly (wrapper fields 1 index, 2 seq, 3 num_frags, 4 payload);
> 2. `CommandPolicy`, which can encode **only** SetCurrentTime (6), GetDeviceStatus (21), DownloadFlashPages (8), and Ack (7), with Ack callable only with an `AckBoundary` token;
> 3. a `FlashPage` decoder that keeps raw bytes and extracts Opus frames;
> 4. an append-only fsynced JSONL `Ledger` scoped by device, session and epoch;
> 5. `AckBoundary` (the highest contiguous verified index, plus the reasons it is blocked);
> 6. an `Archive` writer for the layout in §3, including an Ogg Opus muxer (16 kHz mono, 20 ms).
>
> Port behaviour, not code, from Omi `fab07e226686d94f8ae506f5f83c64de947f53b6` (`app/ios/Runner/Limitless/LimitlessProtocol.swift`, `LimitlessFlashDrainEngine.swift`, `app/ios/Runner/Batch/*`) and pendant-cli `5e0eace94042096a74944861cc4d60060cd3aa8f` (`src/pendant_client/session.py`, `ble.py`). Cite file:line in a comment for every protocol constant, and add MIT attribution to `NOTICE`.
>
> Do **not** copy Omi's ACK watermark: it advances by `max(index)`, even for pages with no frames (`LimitlessFlashDrainEngine.swift:226-235`). Ours must be contiguous and verified.
>
> Tests:
> - Copy Omi's synthetic golden fixtures (`app/test/fixtures/limitless_golden/*.json`) with attribution.
> - Add synthetic page sequences covering gaps, reordering, empty and failed decodes, high-entropy pages, replay, index wrap, a crash between write and ledger commit, and an unavailable backup.
> - Add a source-scan test that fails if the strings `UnpairBluetooth`, `FactoryReset`, `ClearPendantStorage`, `ResetDevice`, `SetServerPublicKey`, `PerformFirmwareUpdate` or opcode 15 appear in `Sources/`.
>
> Add a GitHub Actions workflow that runs `swift test` on Linux.
>
> No network code, no dependencies, no real audio. Do not attempt any Bluetooth or device interaction. Finish with the PR description containing the §7 checklist with each item answered.

### Template for later milestones

> Continue in `tinatsntx/pendant`, branch `ios/m<N>-<name>`, from `main`. Read `docs/iphone-app-plan.md`; §1 is mandatory. Implement only Milestone M<N> as defined in §4, meeting its "Done when" column. Do not implement later milestones. Anything that would run on Tina's iPhone or Pendant must be a build and a written step-by-step test script for Tina; do not run it. Open a PR with the §7 checklist answered.

---

## 7. Safety checklist (every PR)

- [ ] No destructive opcode or command is present (the source-scan test passes).
- [ ] An ACK can be sent only through `AckBoundary`, and in this milestone it is compiled out or enabled as the plan says.
- [ ] Raw page bytes are archived before any decode-dependent step.
- [ ] No network APIs are linked; no runtime model download; no analytics or crash SDK.
- [ ] Every new dependency is listed with its license in `NOTICE`, and Tina has approved it.
- [ ] Only synthetic fixtures; no real audio, transcripts or personal data.
- [ ] Every new protocol constant cites a pinned source line, or is marked `// UNVERIFIED` with a fail-safe test.
- [ ] Capture files use `CompleteUnlessOpen`; behaviour with a full disk or locked files is tested.
- [ ] Nothing in the PR asks Codex or CI to touch a device.

---

## 8. Claude's final review on the Mac

1. **Environment:** record the Mac model, macOS, Xcode, iPhone model and iOS version, and confirm the Xcode version supports Tina's iOS.
2. **Build:** a clean build; `swift test` for `PendantCore`; `xcodebuild test` for the app; zero warnings in the protocol, ledger and BLE code.
3. **Static audits:**
   - forbidden opcodes and strings;
   - every call site of `ack`;
   - linked frameworks: no networking;
   - `Info.plist`: only the needed background modes (`bluetooth-central`, plus `processing` for transcription), the AccessorySetupKit keys, and usage strings;
   - entitlements;
   - file-protection classes;
   - the dependency list and its licenses;
   - bundled model files hashed and pinned.
4. **Behaviour on synthetic data:** replay the synthetic BLE page stream through the capture pipeline, including injected crashes at every stage. The ledger and the boundary must never ACK past an unverified page.
5. **On-device steps:** only those Tina approved for the current milestone, run by Tina from the written script. Claude reads the logs.
6. **Round trip:** export a synthetic day from the phone and run `archive_verify.py scan` on the PC. It must pass.
7. **Report:** a written verdict per milestone gate, each item pass / fail / unknown, with evidence. A failed safety gate can't be outweighed by other scores.

---

## 9. Decisions only Tina can make (needed by the milestone shown)

| Decision | Needed by |
|---|---|
| Finish Phase 0: the six blocked exports (expiring about Nov 5–6), then two encrypted copies off the C: drive | **Before M2** |
| Mac model and macOS version; iPhone model and iOS version | M1 |
| Free signing (rebuild every 7 days from the Mac) or the paid program (annual fee) | M1 |
| Does she need transcripts the same day, or is overnight processing enough? How many hours a day? | M5–M6 scope |
| Approve the M2 probe | M2 |
| Transition decision if M2 fails: reset or not, and before or after Dec 1 | M3 |
| 2026-12-02, Tina approved Keeper’s Phone copy + iCloud Backup policy under rule 3. Automatic freeing defaults on after the supervised trial passes. | M4, decided |
| 2026-12-02, Tina approved inclusion of the raw archive and ledger in encrypted iCloud device backup. | Backup decided |
| 2026-12-02 — Tina selected iCloud Drive for recordings older than 30 days (adjustable from 7 to 365). After verified upload and a durable receipt, the phone releases the raw page. The Drive document then holds the original and device backups no longer contain that local raw file. | M6 |
| Codex's access: allowed to push branches and open PRs in `tinatsntx/pendant`? | M0 |

---

## 10. Risks specific to an agent-built app

| Risk | Mitigation |
|---|---|
| Codex invents or misremembers a protocol detail | Citation rule (§1.7), golden fixtures, fail-safe `// UNVERIFIED` handling, Claude's line-by-line protocol review |
| Codex copies Omi's watermark ACK | Called out explicitly in the M0 prompt; the AckBoundary tests would fail |
| Codex pulls in a convenient dependency that phones home | Dependency allowlist, network-linkage test, `NOTICE` review |
| A "helpful" device test run by an agent | Rule §1.1; device steps exist only as scripts for Tina |
| Scope creep: features before reliability | Strict milestone order; later milestones are not implemented early |
| Signing lapses (7-day free profiles) and the app stops launching | Choose signing at M1; with free signing, the capture design must survive a missed re-sign without losing data (data stays on the Pendant until ACKed) |
| The Mac can't run a suitable Xcode | Found at M1; fallback is the Windows drain-station path in `pendant-plan.md` |
