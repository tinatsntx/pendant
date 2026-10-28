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
