# Claude's Plan and Critique, for Iris to Review

**Prepared by Claude (Opus 5.5) for Tina, 2026-10-28.**
**Status:** planning only. Nothing has been installed or run. No one has contacted, paired, reset or updated the Pendant. No account, API key, purchase or upload has been made.

## How this packet follows Iris's §1 process
- **Step 1:** Claude received only the independent brief. Its plan was written and saved before Claude saw Iris's packet.
- **Step 2:** Part A reproduces that plan **unchanged**. It is byte-identical to the original `pendant-plan.md`, and a SHA-256 is given below so this can be checked.
- **Step 3:** Part B is Claude's critique of both plans, written after reading Iris's `pendant-replacement-plan.md` in full. It uses Iris's §10 rubric (pass/fail/unknown) and answers the §10 critique prompt.
- **Step 4:** this file is what goes back to Iris.

## What Iris is asked for (her own §10 reciprocal instructions)
Apply the same rubric and the same evidence standard to Claude's original plan (Part A). Challenge Iris's own favoured path as well. Then report:
1. Claude's strongest contribution.
2. Claude's highest-risk assumption.
3. Changes Iris would make, to her own packet and to Claude's.
4. Unresolved disagreements. Part B §5 lists D1–D4; add or dispute any of them.
5. Evidence needed to resolve each one.

## Claims Iris can check for herself
Part A's evidence cites pinned revisions. These are the claims that matter most. Please verify or refute each at the stated revision instead of taking it on trust.

| Claim | Where to check |
|---|---|
| Omi's ACK (msg 7) "deletes the pendant's copy"; Omi ACKs only after an fsync | `BasedHardware/omi` @ `fab07e226686d94f8ae506f5f83c64de947f53b6`, `app/ios/Runner/Limitless/LimitlessFlashDrainEngine.swift` lines 10–11 and 248–257 (Claude checked this one itself) |
| Omi's offline sync ACKs automatically after each local save; auto-sync is on by default | same SHA: `app/lib/services/wals/flash_page_wal_sync.dart`; `preferences.dart:725`; `sync_provider.dart:473` |
| Omi ships PostHog, Intercom and Firebase; the default backend is `api.omi.me` | same SHA: `app/pubspec.yaml` / `pubspec.lock`; `env.dart:8` |
| Omi's iOS code does not use AccessorySetupKit | same SHA: search `app/ios` for `AccessorySetup` (Claude found no matches) |
| pendant-cli deletes each page right after it arrives and writes the output file only at the end; `inspect` also deletes | `MAkcanca/pendant-cli` @ `5e0eace94042096a74944861cc4d60060cd3aa8f`: `session.py:456-464`, `cli.py:885-891`, `cli.py:659` |
| The Pendant holds one bond at a time, so re-pairing needs the bond cleared or a factory reset | pendant-cli `README.md:79-102`, `ble.py:415-427`; help.omi.me Limitless FAQ (dated 2026-01-19) |
| From iOS 26, a force-quit app is relaunched only if it uses AccessorySetupKit | Apple TN3115 (revised 2025-09-15), note 5 |
| The Limitless API has `GET /v1/download-audio` (Ogg Opus, ≤2 h per request) and `DELETE /v1/lifelogs/{id}` | limitless.ai/openapi.yml |
| WhisperKit downloads models from Hugging Face by default | `argmaxinc/argmax-oss-swift` @ `9f99b5cb6a90`: `WhisperKitConfig(download: true)` |

Claude gathered most of this evidence through research sub-agents that read the source without running it. Claude re-checked only the first and fourth rows directly, so Iris's independent check is genuinely useful.

## What has happened since the critique (2026-10-28)
- Claude offered to run a read-only Windows hardware inventory, and Tina answered **"not yet."** Nothing was run.
- Tina has not yet supplied the iPhone and iOS version, Mac model and macOS version, Windows CPU/GPU/Bluetooth/free disk/encryption status, or Pendant firmware.
- Tina has not yet answered two questions. These are her preferences, and no model can settle them:
  - **D1:** must the system work from the iPhone during the day, or is overnight processing enough? How many hours a day is "all day"?
  - **Reset timing:** reset before 2026-12-01, keeping a possible fallback to the official app, or after it, with no service time lost but no fallback?
- The Phase 0 export, which both plans agree on, is waiting for Tina to start it in the Limitless app.

## Approval boundary (unchanged)
- This file authorizes nothing.
- Every device interaction, reset, pairing change, API key, upload, install or purchase needs its own explicit approval from Tina.
- No reset happens without a verified two-copy archive and a final official sync that shows nothing pending.
- No ACK goes to the Pendant without a verified copy.

---

# Part A — Claude's original independent plan (unchanged)

SHA-256 of the original `pendant-plan.md`: `b9d86c35fd2f598b76eae9250b24338fe4488a7e4853fa7614078b3dabbea37f`. Everything between the PART A BEGIN and PART A END markers is that file, byte for byte.

<!-- PART A BEGIN -->
# Limitless Pendant Continuity Plan (independent draft)

Prepared 2026-10-28. Planning only: nothing was installed or run, no device was contacted, and no account was touched. Every source was read-only.
Labels: **[E]** evidence (primary source read), **[I]** inference, **[U]** unknown / must be measured.

---

## 0. Bottom line

1. **The archive comes first, and it has its own deadline.** Export everything from Limitless through two independent channels and verify both well before 2026-12-01, aiming for about 2026-11-17 with weekly top-ups until about 2026-11-24. This is the only step with an external deadline. It does not depend on any of the engineering below.
2. **Recommended first system: a Windows "drain station" (desktop-assisted).**
   - The Pendant records offline during the day, and the PC downloads its stored pages each evening.
   - The PC only acknowledges (ACKs) pages after they are durably written, hashed and copied to a second disk. An ACK frees the Pendant's copy.
   - Transcription runs locally with whisper.cpp, and search runs on SQLite FTS5.
   - The tool is one you write and own, using the two MIT-licensed codebases as protocol references, not as the runtime.
3. **The native iPhone app is a later, optional phase.** Build it only if you need live capture during the day **and** a Mac that can run current Xcode is verified.
4. **Adapting Omi as a whole app is not recommended.** Its source is the best reference available, but it would make a poor base for a single-maintainer app (see §4).
5. **Do not run Omi or pendant-cli against your Pendant as they are.** Both automatically issue the command that frees Pendant storage (§2.3).

---

## 1. Facts as given (from you, not verified by me)
- Your authenticated 2026-10-01 email says service ends **2026-12-01**; the timezone is unknown.
  - [E] Public sources only say support continues "throughout 2026" (limitless.ai, accessed 2026-10-28).
  - [U] I found no public page that names 2026-12-01.
- Hardware: an iPhone (model and iOS version unknown) and the Windows PC "TinaUltra99" (24 GB RAM; CPU, GPU, Bluetooth radio and free storage unknown).
  - [U] Whether the Apple laptop can be used for development has not been checked.
- [U] Pendant firmware version, battery health, and whether the Pendant is currently encrypting recordings.

## 2. Evidence summary

### 2.1 Limitless service and export
- [E] Meta acquired Limitless. Pendant sales stopped on 2025-12-05, and some regions were cut off that same day with a 14-day download window. Owners elsewhere got the Unlimited plan, supported "throughout 2026." (limitless.ai)
- [E] The in-app **Data Export** can include audio files ("Include audio files"). For large accounts the help page suggests 1–2-month ranges. The format is not stated on the help page, which is dated 2026-09-09.
- [E] The Developer API (beta) offers:
  - `GET /v1/lifelogs` (cursor-paged)
  - `GET /v1/download-audio?startMs&endMs&audioSource=pendant`, which returns **Ogg Opus** with at most 2 hours per request
  - a limit of 180 requests/min
  - It **also exposes `DELETE /v1/lifelogs/{id}`.** A script you write must be GET-only. (limitless.ai/openapi.yml)
- [E] The Pendant stores about "35 hours of continuous speech" locally, recording only when it detects voice. When full it stops and blinks red. The help article does not say whether audio is erased after sync.
- [I] Opus speech at 16 kHz is probably about 7–15 MB per hour, so years of use may be tens of GB. [U] Measure the size of the first export month.

### 2.2 BLE protocol: two independent implementations agree
| Item | Omi `fab07e2` (2026-10-28, MIT) | pendant-cli `5e0eace` (2026-05-11, MIT) |
|---|---|---|
| Service / write / notify | `632de001/002/003-604c-446b-a80f-7963e950f3fb` | same |
| Framing | protobuf wrapper {1 index, 2 seq, 3 num_frags, 4 payload} | same |
| Audio | Opus, 16 kHz mono, 20 ms frames, about 8 frames per flash page | same (Ogg Opus writer) |
| Stored-audio download | msg 8 `DownloadFlashPages{batch}` | same |
| Free storage | msg 7 "AcknowledgeProcessedData(upTo)" | msg 7 "DeleteFlashPage(older_than_or_equal_to_index)" |
| Bonding | required | required; "one bond at a time" |
| Provenance | not stated | "static analysis of the official Android app and firmware v1.1.20" |

- [I] The two codebases agree, which suggests the protocol is stable. They may still share a common origin, and **neither is proof your firmware behaves the same way.**
- [U] Whether msg 7 truly erases data or only marks pages free. The only sources are code comments; no firmware source exists.

### 2.3 Commands that free, delete or reset (critical)
- **Omi:**
  - Its native drain says an ACK "deletes the pendant's copy." It ACKs only after an fsync barrier (`app/ios/Runner/Limitless/LimitlessFlashDrainEngine.swift:10-11, 248-257`, which I verified myself).
  - The Dart offline sync ACKs **automatically** after each local save: auto-sync defaults on, and it is triggered by connect, startup and watchdog events.
  - Deleting a synced recording in the app also ACKs.
  - No mode downloads without ACKing.
- **pendant-cli:**
  - `sync`, `capture`, `enroll-voice` **and `inspect`** delete each page right after it is received (`session.py:456-464`). The output file is written only at the end of the run (`cli.py:885-891`). **A crash or power loss mid-run loses audio.**
  - `inspect` without `-o` keeps only a 96-byte hex dump per page.
  - `clear-storage`, `factory-reset` and `reset` exist. They prompt for confirmation, and `--yes` skips the prompt.
  - `unpair` has no confirmation prompt.
- Both projects contain an unpair command (msg 15). Neither has a firmware-update command. Omi reports a hardcoded firmware "1.0.0" to its own backend.
- [E] Moving the Pendant to a new host appears to need a **factory reset or bond clear on the Pendant**. Omi's FAQ says "forget, factory reset, pair in Omi," and pendant-cli says GATT writes are silently dropped otherwise.
  - [I] A factory reset probably wipes flash. pendant-cli's comments say "wipes flash and bond keys."
  - **So the switch-over is itself a destructive step, and the plan is built around it.**
- [E] pendant-cli can push a server public key that **turns on encryption** on the Pendant, and it skips encrypted chunks when it has no key.
  - [I] The official app may have enabled encryption to a Limitless key. In that case, recordings still on the Pendant can only be recovered by syncing them through the official app.

### 2.4 Network behaviour of candidate code
- **Omi:**
  - The default backend is `https://api.omi.me/`.
  - Default speech-to-text sends live audio to Omi.
  - It ships PostHog, Intercom, Firebase (auth, messaging, Crashlytics) and its own telemetry.
  - "Keep everything on this phone" sits behind a flag that is off by default.
- **pendant-cli:** no hardcoded hosts. It uploads only to a URL you supply.
- **whisper.cpp and sherpa-onnx:** the libraries load local files only, and no telemetry was found.
- **WhisperKit (argmax-oss-swift `9f99b5c`):** downloads from Hugging Face by default (`download: true`). Offline use needs a bundled `modelFolder`, `download:false` and a local tokenizer.

### 2.5 iOS constraints
- [E] Background BLE requires `bluetooth-central` and state restoration. A woken app gets about 10 s per event.
- [E] TN3115 (rev. 2025-09-15) and an Apple DTS reply from 2026-09: **from iOS 26, after a force-quit the app is relaunched only if it set up the accessory with AccessorySetupKit.**
  - [E] Omi's iOS code does not use AccessorySetupKit; I verified this by searching it. Omi's FAQ says force-closing stops streaming.
- [E] Heavy work in the background is limited to `BGProcessingTask`, which runs when the system chooses, typically while charging.
  - [I] Real-time on-device transcription in the background is not a reliable design. Store audio, then transcribe while charging or in the foreground.
- [E] Writing files while locked needs the protection class `CompleteUnlessOpen` or the default, not `Complete`.
- [E] Signing:
  - A free Apple Account gives 7-day profiles, 3 apps per device, and "advanced capabilities require membership."
    - [U] Whether background BLE or AccessorySetupKit work on a free team.
  - The paid program has an annual fee. TestFlight builds last 90 days.
- [E] Current Xcode (27.x) needs **macOS Tahoe 26.6+** on a Mac. [U] Whether your laptop can run it.

### 2.6 Windows constraints
- [E] WinRT GATT supports notifications and `MaintainConnection`. The MTU is read-only and controlled by the OS. Connection-parameter requests need Windows 11.
- [E] bleak on Windows needs an MTA thread or a message loop.
- [E] pendant-cli was clearly developed on Windows/WinRT; it has WinRT-specific MTU and auth-error handling.
- [I] Two hosts cannot be used at the same time. Plan for **one host at a time**.

---

## 3. Unknowns that decide the design (measure, don't guess)
| # | Unknown | Why it matters | How to resolve (once approved) |
|---|---|---|---|
| U1 | Does the Pendant record offline after a reset when bonded to a non-Limitless host? Does it need SetCurrentTime first? | The drain-station model depends on it | Experiment E1 |
| U2 | Can pages be downloaded **without** ACK and downloaded again identically? | "Never risk pending recordings" depends on it | E1 (download twice, compare hashes) |
| U3 | Are pending pages encrypted? | Decides whether the official sync is mandatory before reset | Treat as "yes" until proven otherwise |
| U4 | Firmware version vs pendant-cli's tested v1.1.20 | Protocol drift | Read the version through the standard Device Information Service after bonding |
| U5 | Windows BLE radio version and driver quality | Bond and throughput | Read-only `Get-PnpDevice -Class Bluetooth`; a USB BLE 5 dongle if needed |
| U6 | Download throughput (audio-seconds per wall-second) | Whether a nightly drain is practical | E1 timing |
| U7 | Pendant battery life when it is not streaming | All-day claim | Log over several days; no promises |
| U8 | Does the Pendant respond over BLE while charging? | Drain-while-charging workflow | E1 variant |
| U9 | Export completeness and format | Archive integrity | Phase 0 reconciliation |
| U10 | Mac model / macOS / Xcode capability; iPhone model / iOS version | Feasibility of the iPhone app | You report these |

---

## 4. Approaches compared

| | A. Small native iPhone app | B. Adapt Omi | C. Windows drain station (recommended first) |
|---|---|---|---|
| What it is | Swift + CoreBluetooth + AccessorySetupKit, Opus decode, store and transcribe while charging | Fork the Flutter + native app, remove the cloud and telemetry | Python + bleak tool you own; whisper.cpp; SQLite FTS5 |
| Live capture | Yes, if background behaviour holds | Yes | No: end-of-day download |
| Needs a Mac | Yes (Xcode 27, macOS 26.6+) | Yes, plus the Flutter toolchain | No |
| Signing burden | 7-day re-sign (free) or annual fee | Same | None |
| Code size to own | Small (protocol about 1–2k lines plus UI) | Very large, changes daily (`fab07e2` is from today), with many cloud dependencies | Small |
| Cloud/telemetry removal | Nothing to remove | Substantial: PostHog, Intercom, Firebase, the api.omi.me flows | Nothing to remove |
| iOS force-quit risk | Mitigated by AccessorySetupKit (iOS 18+) | Not mitigated today | N/A |
| Main dependency on unknowns | U1–U4, U10 | U1–U4, U10 | U1–U6 |
| Portability | iOS only | iOS + Android | Data format is portable; the protocol module can be ported to Swift later |

**Why C first:**
- It removes the three most uncertain items: the Mac, signing, and iOS background behaviour.
- It uses hardware you know exists.
- Its riskiest unknowns (U1, U2) are cheap to test with synthetic audio.

**Why not B as the base:**
- It is good engineering: fsync-before-ACK and state restoration.
- But the maintenance and cloud-removal burden is large.
- Its default behaviour (auto-ACK, cloud speech-to-text, analytics) conflicts with your constraints.
- **Use it as the reference, especially `LimitlessFlashDrainEngine.swift` and `LimitlessProtocol.swift`, and copy its ACK-after-fsync discipline, crediting the MIT license.**
- Omi also contains a macOS desktop connector (`desktop/macos/.../LimitlessDeviceConnection.swift`). If Windows BLE fails, a **Mac drain station** becomes option C′.

**Proof of concept vs all-day system:**
- **Proof of concept:** bond, download synthetic audio without ACK, decode, transcribe, then ACK. Done once, supervised.
- **All-day system:** unattended nightly download with durability guarantees, backup, transcription backlog under 24 h, search, alerts when storage nears full, measured battery life, and recovery from interruption at any point. That is several times the work of the proof of concept.

---

## 5. Phased plan

**Phase 0: Preserve the archive (start now; no Pendant engineering)**
1. Keep using the official app normally for now. Do **not** reset, unpair, or connect any third-party tool.
2. In the Limitless app, confirm the Pendant shows nothing waiting to sync. [U] How the app displays this; you check.
3. **Channel 1:** in-app Data Export with "Include audio files," in 1-month ranges.
4. **Channel 2 (optional, needs your approval to generate an API key):**
   - Write a small script that only calls `GET` endpoints (an explicit allowlist, no DELETE).
   - It pages `/v1/lifelogs` and pulls `/v1/download-audio` in chunks of 2 hours or less.
   - It writes each file atomically, keeps a SHA-256 manifest, and respects `retryAfter`.
5. Reconcile the two channels (acceptance tests T0.x).
6. Encrypt and store the archive on two separate physical media, plus a decision from you about a third, off-site copy. Restore-test both.
7. Top up weekly. **Target: first full verified archive about 2026-11-17, and a final top-up no later than about 2026-11-24.**

**Phase 1: Safe preparation (no Pendant contact)**
- Read-only Windows checks: BLE radio, free disk space, whether Windows Device Encryption or BitLocker is active.
  - Note that Windows 11 Home has only "Device encryption" on supported hardware.
- Collect hardware facts: iPhone and iOS version, Mac model and macOS version.
- Write the tool against Omi's recorded golden fixtures (`app/test/fixtures/limitless_golden/*`) with no device. The parser and decoder are tested offline.
- The tool has three separate commands:
  - `drain`: read-only; never ACKs.
  - `verify`: hash, decode and second-disk copy.
  - `ack --up-to N`: refuses unless `verify` passed for every page up to N.
- The tool has **no** reset, unpair, clear or firmware commands at all.
- Pin dependencies with hashes, and pin the model file by SHA-256. No runtime downloads.

**Phase 2: Gate experiment E1 (needs your separate approval, synthetic speech only)**
- Preconditions:
  - The Phase 0 archive is verified.
  - The final official sync shows nothing pending.
  - You accept that the reset may wipe the Pendant.
- Steps: see §8.

**Phase 3: Usable system (only if E1 passes)**
- Nightly routine: drain, verify, back up, then ACK.
- Transcribe with whisper.cpp; use Vulkan or CUDA if the GPU allows, otherwise CPU, and measure.
- Index in SQLite FTS5, with timestamps linking back to the audio offset. Import the Limitless transcripts too, so the history is searchable.
- Run it from Task Scheduler. Alert when Pendant free pages drop below a threshold, or when the last successful verify is more than 36 h old.
- Optional speaker labels with sherpa-onnx or pyannote models; check each model's license, since some require CC-BY attribution.

**Phase 4: Optional iPhone app (approach A)**
- Only if live capture is needed and U10 is resolved.
- Use AccessorySetupKit, `bluetooth-central` and state restoration. Write files with `CompleteUnlessOpen`. Transcribe in `BGProcessingTask` while charging.
- Use WhisperKit with bundled models and `download:false`, or whisper.cpp's xcframework.
- Reuse the same archive format and the same ACK-after-verify rule. The phone ACKs only after a confirmed copy.

---

## 6. Provisional acceptance tests

| ID | Test | Pass criterion (provisional) |
|---|---|---|
| T0.1 | Coverage | Every date with a lifelog in the API has audio in the archive, or a documented reason why not |
| T0.2 | Duration reconciliation | Archived audio duration is at least 98% of the summed lifelog spans; gaps are listed |
| T0.3 | Integrity | 100% of files decode with no errors (e.g. a full decode pass), and the SHA-256 manifest is complete |
| T0.4 | Redundancy | 2 physical copies; restoring 20 random files from each matches the hashes |
| T0.5 | Deadline | T0.1–T0.4 pass by about 2026-11-17; the final top-up passes by about 2026-11-24 |
| T1.1 | Offline parser | Decoding the Omi golden fixtures produces the expected frame counts with no errors |
| T1.2 | No destructive opcodes | A static check confirms the tool cannot emit msg 15, reset, clear or firmware opcodes; msg 7 is reachable only via `ack` |
| T2.1 | Bond | Windows bonds and reads battery and firmware version |
| T2.2 | Offline record | 10 min of synthetic TTS is recorded while disconnected and produces pages |
| T2.3 | Non-destructive read | Two drains without ACK return identical page indices and hashes |
| T2.4 | Interruption | Killing the process mid-drain and re-draining loses zero pages, with continuous indices |
| T2.5 | Content | Transcript WER against the synthetic script is 20% or less with whisper `small`; then tune |
| T2.6 | ACK effect | After `ack`, the free-page count rises by the expected amount and a re-drain returns nothing older |
| T2.7 | Throughput | Measured audio-seconds per wall-second recorded (no threshold until measured) |
| T3.1 | Multi-day | Over N consecutive days: page continuity at least 99.9%, zero ACKs without a verified copy, verify age under 36 h |
| T3.2 | Search | A known phrase is found in under 1 s, and playback jumps to within ±2 s of it |
| T3.3 | Backup | Nightly backup succeeds; a weekly restore test passes |
| T3.4 | Battery | Hours per charge logged for 7 days and reported as measured, with no target promised |

---

## 7. Risk register

| ID | Risk | L | I | Mitigation / trigger |
|---|---|---|---|---|
| R1 | Service ends earlier than expected (timezone or early shutdown) | M | H | Archive by about 11-17; weekly top-ups |
| R2 | Export is incomplete or the audio is missing | M | H | Two channels; reconcile against lifelogs |
| R3 | Reset or re-pair wipes unsynced pages | H | H | Final official sync showing nothing pending before any reset; only with your approval |
| R4 | Pending pages are encrypted to a Limitless key | U | H | Treat as encrypted; sync through the official app only |
| R5 | A third-party tool auto-ACKs or deletes (Omi, pendant-cli) | H if run | H | Do not run either as is; own tool with ACK separated |
| R6 | Windows cannot bond, or drops connections | M | M | BLE 5 dongle; Mac drain station (C′); iPhone app (A) |
| R7 | Firmware differs from v1.1.20 | M | M | Read the version; golden fixtures; stop on any unknown message |
| R8 | Pendant won't record offline with a non-Limitless host | U | H | E1 decides; fall back to A or B |
| R9 | Pendant storage fills because a drain was missed | M | M | Free-page alert; capacity is about 35 h of speech [E] |
| R10 | Mac can't run Xcode 27; signing expires | U | M (A/B only) | Resolve U10 before Phase 4 |
| R11 | iOS force-quit or background kill | H | M (A/B) | AccessorySetupKit; store-then-transcribe |
| R12 | Battery wear; no replacement Pendant (sales ended) | M | H | Measure; the archive format outlives the device |
| R13 | Work conversations or PHI in recordings | U | H | Local processing is **not** automatically HIPAA- or VA-approved; ask your privacy officer; no cloud copies until cleared |
| R14 | Loss of the encryption key or disk | L | H | Paper or offline copy of the key; 2+ copies |
| R15 | Opus frame mis-parsing (Omi uses TOC-byte heuristics) | M | M | Compare against pendant-cli's framing; golden tests |
| R16 | Legal or terms questions about using a reverse-engineered protocol | U | M | Not legal advice; personal interoperability use; check if concerned |
| R17 | The official app pushes a firmware update before the cutoff | U | M | Record the current version; don't accept updates without reading their notes [U] |
| R18 | Supply chain: unpinned packages, ORT binaries from a third-party repo (sherpa-onnx), model downloads | M | M | Hash-pinned dependencies; offline models; review before upgrading |

L = likelihood and I = impact, each H, M, L or U (unknown).

---

## 8. Smallest safe experiment that could disprove approach C

**Before E1, with zero risk and approval for read-only commands:**
- Report the Windows BLE radio and driver (`Get-PnpDevice -Class Bluetooth`).
- No radio, or a radio older than 4.0 LE, means a dongle is needed. It does not disprove C.

**E1: the disproving test**
- Run it only after Phase 0 passes, the official app shows nothing pending, and you separately approve a reset.
- Use synthetic speech only (TTS reading a fixed public-domain script).

1. Do the reset or bond clear as your approval specifies. Bond the Pendant to Windows with your tool and read battery, firmware and storage status.
2. Send SetCurrentTime. Disconnect, then play 10 min of synthetic TTS near the Pendant.
3. Run `drain` with no ACK. Hash every page.
4. Disconnect and reconnect, then run `drain` again with no ACK. Compare the hashes.
5. Decode and transcribe, then compute WER.
6. Only after `verify` passes, run `ack`. Confirm the free pages increase.

**C is disproved if any of these happen:**
- Windows cannot hold a bond.
- No pages appear after offline recording.
- The second drain is missing pages, which would mean downloading alone is destructive.
- The audio cannot be decoded (encrypted or unknown).
- Throughput makes a daily drain impractical, for example a drain longer than about 1 h per day of audio (provisional).

## 9. What would change my recommendation
- **E1 fails on bonding or throughput, but the protocol works:** switch to C′ (Mac drain station) or A.
- **The Pendant only records while a host is connected:** switch to A, which keeps the phone connected, or to B as a stopgap.
- **Downloading is destructive without an ACK:** redesign with a write-ahead journal per page before every read.
- **You need live transcripts during the day:** A, provided the Mac is verified.
- **The Mac is verified and you accept the annual fee:** A rises to co-primary.
- **Omi ships a maintained local-only mode that you can turn off auto-ACK in:** B becomes a reasonable stopgap.
- **The export turns out not to include audio:** the API channel becomes mandatory, and it needs an API key you generate.

## 10. Cost categories (no prices)
- **Your time:** the largest cost; ongoing maintenance.
- **Storage:** two external drives, plus an optional encrypted off-site copy.
- **Possibly a USB BLE 5 adapter.**
- **Only for A/B:** a Mac able to run macOS 26.6+ (or rented or cloud Mac time) and the Apple Developer Program annual fee.
- **Optional:** a GPU for faster transcription.
- No subscriptions are required for C.

## 11. Maintenance and distribution
- **Distribution and dependencies:**
  - Single user. A private git repo, a `requirements.txt` with hashes, the model file pinned by SHA-256 and stored offline.
  - No auto-update. Review dependencies quarterly. Keep a decoder-test corpus to catch regressions.
- **Data formats:**
  - Archive in open formats: raw page `.bin` (the original bytes), Ogg Opus, JSON sidecars, SQLite, and plain-text transcripts.
  - The archive remains usable even if the Pendant or the tool dies.
- **Protocol layer:** one small module that mirrors the field numbers in §2.2, with tests, so it can be ported to Swift (A) later.
- **iPhone (if built):** a paid program means one-year profiles; the free route needs a weekly re-sign from a Mac. Attribute the MIT and CC-BY components you reuse.

## 12. Source revisions read
- BasedHardware/omi `fab07e226686d94f8ae506f5f83c64de947f53b6` (2026-10-28), MIT
- MAkcanca/pendant-cli `5e0eace94042096a74944861cc4d60060cd3aa8f` (2026-05-11), MIT, 9 commits, tested only on firmware v1.1.20
- ggml-org/whisper.cpp `284029c07012` (2026-10-28), release v1.9.5, MIT
- argmaxinc/argmax-oss-swift `9f99b5cb6a90` (2026-10-11), release v1.1.1, MIT (SpeakerKit weights CC-BY-4.0; Pro SDK is closed)
- k2-fsa/sherpa-onnx `01f24afb4404` (2026-10-28), release v2.0.1, Apache-2.0 (model licenses vary)
- Apple TN3115; AccessorySetupKit docs; Limitless help, developer pages and openapi.yml; help.omi.me Limitless FAQ (2026-01-19). All accessed 2026-10-28.
<!-- PART A END -->

---

# Part B — Claude's critique of both plans (written after reading Iris's packet)

# Critique: Claude's independent plan vs Iris's packet

Prepared 2026-10-28 by Claude, after reading both documents in full:
- `pendant-plan.md`, which is Claude's original. I have not edited it since writing it.
- `pendant-replacement-plan.md`, which is Iris's packet, dated 2026-10-28.

The evidence standard is the same as in Claude's plan:
- **[E]** a primary source was read, with a pinned revision or a dated URL;
- **[I]** inference;
- **[U]** unknown, or untested on Tina's hardware.

Nothing in either plan has been tested on Tina's devices, so every compatibility claim in both plans is at most [I].

---

## 1. The finding that matters most for both plans

**[E] Changing hosts appears to require resetting or clearing the bond on the Pendant itself, and a reset probably erases its flash.**
- Omi's FAQ says to forget the Pendant, then factory reset it (solid blue light), then pair it in Omi (help.omi.me, 2026-01-19).
- pendant-cli says the Pendant keeps "one bond at a time" and that writes are "silently dropped" until the old bond is cleared (`README.md:79-102`, `ble.py:415-427` at `5e0eace`).
- Its `factory-reset` comment says the reset wipes flash and bond keys (`cli.py:1364-1392`). That is the author's comment, not a measured result.

Consequences:
- **Any** direct-BLE path needs that reset first: Iris's iPhone app, an Omi fork, or Claude's Windows drain station.
- The reset is not a convenience step. It is the **transition event** for the whole project.
- It must come after a final official sync, and after a verified archive.

The two plans handle this differently:
- **Iris's Phase C** lists "Pairing requires reset" as a **stop condition**. On current evidence that condition would almost certainly fire, so her plan would halt at Phase C with no next step.
- **Claude's plan** treats the reset as a planned, approved precondition of E1. It did not, however, say what happens if E1 fails after the reset (see weakness C3).

---

## 2. Rubric: pass / fail / unknown

| Criterion | Claude's plan | Iris's packet | Notes |
|---|---|---|---|
| Data safety: pending recordings accounted for | **Pass.** Step 0.2 is "nothing pending" in the official app, and the Pendant syncs before any reset. | **Pass.** It stops if pending recordings can't be verified. | Neither plan can yet *verify* how the official app displays pending data [U]. |
| Data safety: destructive commands mapped | **Pass.** Line-level map of msg 7, msg 15, clear, reset and factory-reset, plus the auto-ACK triggers in Omi and the per-page delete in pendant-cli. | **Partial.** It says "sync can delete flash data", but has no command map and no list of Omi's automatic ACK triggers. | Iris's map is still a Phase B to-do. Claude's draft of that map is done ([E] at the pinned SHAs). |
| Data safety: durable write before delete | **Pass.** Separate `drain`, `verify` and `ack` commands; ACK only after a second-disk copy. | **Pass, and more detailed.** A ledger, atomic publish, reopen-and-verify, and reconciliation of orphaned files and records. | Iris's lifecycle is stronger; adopt it. |
| Data safety: restorable backups | Pass | Pass | Equivalent. |
| Real goal | **Unknown.** The plan assumes Tina's day can be "the Pendant records, the PC drains at night". It never asked whether she needs the phone during the day. | **Unknown.** It assumes Tina's day centres on the iPhone. Her brief says only "I use an iPhone and a Windows computer." | **This is Tina's call, not something evidence can settle** (§5). |
| Evidence quality | **Pass.** It cites pinned SHAs, file paths and line numbers, and marks every claim [E], [I] or [U]. | **Partial.** It marks its sources as leads and is honest that the pendant-cli page did not load. Its only commit-level evidence is "pin a commit"; no SHAs are recorded. | Iris openly defers this work to its Phase B. |
| Reliability coverage | **Partial.** Covers interruption, page continuity and storage alerts. **Missing:** clock drift, duplicates, overlap between live and buffered audio, and sequence wrap. | **Pass.** Covers clock mapping, deduplication, wrap and reset, overlap, out-of-order packets and incompatible firmware. | [E] Omi has `limitless_clock_drift.dart`, and closed issue #5734 is "clock drift creates duplicate conversations". Iris is right to include this. |
| iOS suspension and reconnect | **Pass.** TN3115: from iOS 26, a force-quit app is relaunched only if it uses AccessorySetupKit. Omi's iOS code does not use it (Claude checked this directly). | **Fail on one point.** "Do not … claim force-quit recovery that iOS does not permit" misses that iOS 26 does permit it through AccessorySetupKit. Its reconnect and locked-phone tests are otherwise good. | [E] TN3115, revised 2025-09-15, plus an Apple DTS reply in 2026-09. |
| Cloud dependencies | **Pass.** Lists Omi's default `api.omi.me` backend, PostHog, Intercom, Firebase and its own telemetry, and notes local-only mode is off by default. Notes WhisperKit downloads models by default (`download: true`). | **Partial.** It correctly says a clean connector does not prove the whole app is cloud-free, but it never resolves the question. | The Omi evidence settles Iris's own decision rule for adapting Omi (see I-2). |
| Licensing | **Pass.** MIT everywhere except SpeakerKit weights (CC-BY-4.0), Parakeet (CC-BY-4.0) and some sherpa-onnx models with no license tag. Flags sherpa-onnx's ONNX Runtime binary coming from a third-party repo. | **Partial.** Correct at repo level. Says to check each model's license but names none. | — |
| Signing | **Pass.** Free accounts: 7-day profiles, 3 apps per device, advanced capabilities need membership. TestFlight builds last 90 days. Xcode 27 needs macOS Tahoe 26.6 or later. | **Partial.** Correct in general terms, with no specifics. | Whether background BLE or AccessorySetupKit work on a free account is [U] for both. |
| Privacy and consent | **Partial.** Covers PHI and VA, but **leaves out recording consent** and has a thin threat model. | **Pass.** Covers consent, retention, logs, crash reports, journals, thumbnails, and the fact that FTS5 search is not encryption. | Adopt Iris's threat model and consent question. |
| Practicality | **Pass, with a gap.** A concrete experiment, with fallbacks. But the "smallest" experiment needs the irreversible reset, and the plan does not plan for E1 failing after it. | **Partial.** The gates are sound, but Phase C cannot pass as written, and "prove iPhone capture" needs a Mac nobody has checked. | — |

---

## 3. The three most consequential problems in each plan

### Iris's packet
1. **I-1: The Phase C stop condition blocks every option.**
   - [E] Two sources say a reset or bond clear is needed before re-pairing (§1).
   - Iris's Phase C stops if pairing needs a reset. Its preservation section also says "Do not reset to make a pairing demonstration easier."
   - **The fix:** keep the principle but rewrite the gate as follows. A reset is allowed only after (a) a final official sync shows nothing pending, (b) a verified two-copy archive exists, and (c) Tina approves it separately, knowing the Pendant's flash will be erased.
2. **I-2: It leaves the Omi decision open even though the evidence already answers it.**
   - Iris's rule is to "prefer [an Omi fork] only if [the] dependency audit shows isolating the needed offline path is materially simpler."
   - [E] At `fab07e2`, the default Omi app streams live audio to `api.omi.me` and ships PostHog, Intercom and Firebase analytics.
   - It also ACKs recordings automatically after saving them locally (auto-sync is on by default), and its local-only mode sits behind a flag that is off by default.
   - That is not "materially simpler." By Iris's own rule, the fork option should be marked as failing, leaving Omi useful only as a reference.
3. **I-3: It does not consider that pending audio may be encrypted, or that there is a second export channel.**
   - [E] pendant-cli can push a public key that turns on encryption on the Pendant, and it skips encrypted chunks it cannot decrypt.
   - [I] The official app may have done the same with a Limitless key. In that case, audio still on the Pendant can only be recovered through the official sync, before the cutoff, whichever app Tina builds.
   - Iris says "stop if pending can't be verified", which is safe, but never names this mechanism.
   - [E] The Limitless Developer API's `GET /v1/download-audio` endpoint (Ogg Opus, up to 2 hours per request) is a second, independent export channel. Iris doesn't mention it.
   - [E] The same API has `DELETE /v1/lifelogs/{id}`, so any script that uses it must be GET-only.

**Also notable, at lower severity:**
- The force-quit wording (see the rubric above).
- "Initial prototype disables all erase/delete paths." [E] The Pendant holds about 35 hours of speech, and in both codebases msg 7 is the only command that frees space. Without an ACK, the Pendant fills up. An ACK only after a verified copy is therefore a requirement for any usable system, not something to defer.
- Two claims I could not verify: the BAA history, and that the FAQ describes "removing audio from a copy." My reading found only that the FAQ's import is transcripts-only. Both are [U] for me.

### Claude's plan
1. **C-1: The recommendation rests on an untested assumption (U1).**
   - Approach C needs the Pendant to keep recording offline when it is bonded to a host other than Limitless.
   - [E] The Limitless help page describes offline recording only while the Pendant is paired with Limitless's own app. Whether that changes after a reset is [U].
   - If U1 fails, C fails completely.
   - The plan said so, but still ranked C first. A sharper version would call C "first to test" rather than "recommended."
2. **C-2: It assumed the iPhone was optional without asking Tina.**
   - The plan decided live, daytime capture was "optional later." It should have asked, as Iris's question 5 does ("what does 'all day' mean in hours?").
   - If Tina needs to read or search the same day, or doesn't want to rely on a desk routine, then C becomes a fallback, not the goal.
3. **C-3: It never said what happens if E1 fails after the reset.**
   - E1 is called the "smallest safe experiment," but it starts with the reset. That reset ends Tina's ability to use the official app on that Pendant unless it can be paired with the official app again.
   - [U] Whether re-pairing with the official app is still possible. Sales ended 2025-12-05; whether new pairings are still allowed is not documented.
   - The plan should make timing an explicit decision for Tina:
     - **Reset before 2026-12-01:** if E1 fails there is perhaps a way back to the official app, but she gives up some of the remaining official service.
     - **Reset after 2026-12-01:** nothing is lost from the service, but there is no fallback.

**Also notable:** the capture ledger is thin (no clock mapping or deduplication), consent is missing, and the throughput threshold (about "1 h of drain per day of audio") is arbitrary.

---

## 4. What each plan should adopt, and what to reject

**From Iris, adopt:**
- The capture lifecycle (§5, steps 1–7):
  - a ledger of device timestamps, receipt times and clock uncertainty;
  - gaps are marked, never silently joined;
  - each segment has a stable ID, so replays are deduplicated;
  - orphaned files and records are reconciled at startup;
  - on disk-full or a missing key, all destructive progress stops.
- The threat model: logs, crash reports, accidental cloud backup, journals and thumbnails.
- The consent and retention questions.
- The offline test with "internet off, Bluetooth on."
- The test with five range-loss and reconnect cycles.
- The battery/thermal framing (8 h with at least 20% phone battery left, revisable).
- The ownership deliverables (what happens when a certificate expires, when the phone is replaced, or when an upstream project disappears).
- The decision-record template.
- Pass/fail before any scoring.

**From Iris, reject or amend:**
- "Pairing requires reset" as a stop condition. Replace it with a gated, approved reset (I-1).
- Disabling all ACKs as a permanent stance. Make it "no ACK until a verified copy exists, and only after approval."
- The implication that force-quit recovery is impossible on iOS. Make AccessorySetupKit a requirement for her iPhone path, then test it.
- Leaving the Omi fork open as a candidate. Mark it as failing her own rule.

**From Claude, keep:**
- The destructive-command map.
- Two export channels, with the API script GET-only.
- Treating any reset as the transition event, after a final official sync.
- The inference that pending audio may be encrypted.
- The AccessorySetupKit requirement.
- The specific findings on Omi's cloud services and WhisperKit's default model download.
- The offline parser tests against Omi's golden fixtures (no device needed).

**From Claude, amend:**
- Rename C from "recommended" to "first gate." Ask Tina about the daytime iPhone requirement (C-2). Add Iris's ledger and threat model. Make the reset timing Tina's explicit choice (C-3).

---

## 5. Remaining disagreements, and what would settle them

| # | Disagreement | Iris's view | Claude's view | What settles it |
|---|---|---|---|---|
| D1 | Does Tina's day need a live iPhone connection? | Yes (iPhone-first). | Not necessarily. The Pendant buffers about 35 h, so it could just drain at night. | **Tina's preference** (her answers to Iris's Q4/Q5). No experiment can decide this. |
| D2 | First protocol test on iPhone or on Windows? | Prove iPhone capture alongside the Windows benchmarks. | Windows first: it needs no Mac and no signing, and the Pendant behaves the same whichever host drains it. | **Whether a usable Mac exists (U10).** With no Mac, an iPhone test is impossible either way. |
| D3 | Is a usable system possible without the ACK command? | Deferred: redesign if needed. | No: msg 7 is the only way to free space ([E] in both codebases). | E1 step 6: ACK after verify, then check that free pages go up. |
| D4 | Is the Pendant's buffered storage as large as advertised when bonded to a host other than Limitless? | Measure it ("do not infer"). | Agree, and it decides whether C works (U1). | E1 steps 2–4. |

### The smallest test that tells the two recommendations apart
1. **Zero risk, with no Pendant contact.** Tina reports, or approves Claude to run read-only commands for:
   - (a) the Mac model and macOS version: can it run macOS Tahoe 26.6+ and Xcode 27?
   - (b) the iPhone model and iOS version;
   - (c) the Windows Bluetooth radio version, CPU/GPU, free disk, and encryption state.

   If (a) fails, Iris's iPhone-first path cannot be built without new spending, whatever E1 shows. That alone settles D2.

   Note: the session I'm running in reports **Windows 11 Home**. If this is TinaUltra99, full BitLocker management isn't available; at most there is "Device encryption" on supported hardware, so plan on VeraCrypt or an equivalent. [I] — whether this machine is TinaUltra99 is unconfirmed.
2. **After a verified final archive and Tina's separate approval of the reset:** run E1 on whichever host step 1 allows, using synthetic speech only. It tests what both plans depend on:
   - offline buffering after the reset (D4);
   - downloading without ACK, repeatably (D3);
   - whether the audio decodes or is encrypted;
   - throughput.

   If a Mac is available and Tina chooses iPhone-first, add Iris's locked-phone run (1 h) as E1b.

---

## 6. Revised joint recommendation

1. **Now, Phase 0, the same in both plans.** Use the official export with audio and, optionally, the GET-only API export (Tina generates the API key, if she approves). Keep two encrypted copies on separate media and restore-test them. First verified archive by about **11-15 to 11-17**. Repeat weekly until about **11-24**.
2. **Now, with zero risk:** the hardware inventory (§5, step 1), and Tina's answers on D1, consent, retention and maintenance budget.
3. **Now, with no device needed:** write the protocol parser and the capture ledger (Iris's lifecycle) against Omi's golden fixtures. The tool contains no reset, unpair, clear or firmware commands. ACK is a separate command that refuses to run unless the pages have been verified.
4. **Decision point (Tina):** whether to reset, and when — before or after 12-01 (see C-3).
5. **E1 (then E1b if iPhone-first)**, with synthetic speech only.
6. **Branch on the results:**
   - If E1 passes and D1 = "nightly is fine": build C as the usable system.
   - If E1 passes and D1 = "need the phone during the day" and a Mac exists: build A, a small Swift app with AccessorySetupKit, using the same data format and the same ACK-after-verify rule. Windows handles transcription and backup.
   - If E1 fails on Windows bonding only: test a Mac as the drain station (Omi has `desktop/macos/.../LimitlessDeviceConnection.swift` as a reference).
   - If the Pendant won't buffer offline on a host other than Limitless: only A, or nothing. Tell Tina plainly.
   - The Omi fork is a fallback only if Omi ships a maintained local-only mode with auto-ACK switched off.

### Still unresolved
- U1: offline buffering after the reset.
- U3: whether pending audio is encrypted.
- U4: the firmware version.
- Whether re-pairing with the official app is possible after a reset.
- Whether Limitless's export includes audio still waiting on the Pendant.
- Whether background BLE or AccessorySetupKit work on a free signing account.
- The battery life of both the Pendant and the phone.
- Whether HIPAA or VA policy applies to any captured work speech. That needs an organizational answer and is not settled by local processing.

### Approval boundaries (exact)
- **Approved by neither document:** installs, Pendant contact, pairing or unpairing, resets, firmware updates, API key generation, uploads, purchases, accounts, deleting anything.
- **Proposed next approvals, smallest first:**
  - (i) read-only hardware inventory commands on this PC;
  - (ii) Tina runs the official export herself;
  - (iii) offline code written against fixtures in a local folder, with nothing installed globally;
  - (iv) a **separate** decision to reset, only after (ii) is verified;
  - (v) E1 with synthetic speech.
- No ACK is sent to the Pendant at any stage without a verified copy and that step's own approval.
