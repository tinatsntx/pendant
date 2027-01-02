# Saved conversations during sync

See the [user guide](guide.md#today) for the controls. The feed follows saved speech. It can update as a clip commits without waiting for a daily summary. It cannot show words that have not reached the phone.

## Keeping reads independent

- After the one-time date migration, Today can open the existing transcript library while the archive writer is still starting. Day counts come from the local transcript index. An out-of-order save belongs to the day it was recorded.
- The initial excerpt checks up to three recent transcripts against the original pages. It requires readable, settled, empty privacy marks and valid dates, source versions and page spans. Before the writer opens, a read-only check validates the archive markers, ledger pointers, routes, digests, audio and date receipts. It neither repairs files nor requests cloud downloads.
- A cold read is limited to 4,096 pages and 32 MiB of raw data per transcript. Its temporary page index stays private to the preview. An excerpt cannot grant access to sharing, model calls, recording replacement or storage work.
- A new full privacy index wakes the timeline and the open detail page, even without a transcript save. Queue counts update separately. A lock or change to Private marks hides old words. An unsuccessful recheck discards previous text.
- The date and cold preview readers hold read-only directory descriptors per worker. Each decision rereads the files and checks their identities and parent directories. Moving or replacing a directory invalidates the old reader, even if the replacement contains identical bytes.
- A confirmed run of already-saved pages allows the local speech worker to read committed audio. New or repaired pages, out-of-range or malformed messages, storage work, faults and lock changes close that permission. The worker never acquires the radio.
- After two interruptions, a clip yields to other ready work. An active, unlocked app can give it one longer turn when power and temperature permit. The charging retry budget is separate. [Background processing time is scheduled by iOS](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtask).

## Repeated downloads and verification

Keeper can compare interrupted files with committed local bytes without a radio connection. The result describes each file. It cannot provide a storage command or authorize one. An empty file, an inaccessible file or a missing local page still blocks release. Backups include the files in `recovery/pending`.

Keeper checks up to 64 files, with limits of 4 MiB per file and 8 MiB for the entire comparison. **Not checked · size limit** means Keeper skipped the file before reading its contents. It keeps every file, leaves Auto-free paused and offers a backup. Repeating the same download cannot change a file’s size, so the same 24-hour limit on automatic retries applies after a completed sync and a failed storage check.

Automatic sync still asks for current status. After a clean batch and failed comparison, an unchanged window can suppress another automatic download for up to 24 hours. A status-only check cannot extend that period. A changed range, restored match, incomplete batch, fault or manual request is handled independently.

## When the Pendant is full

The open recording session can advance while the stored range stays fixed. For an automatic check, a complete, verified STOP on the same recorder, full range and capacity permits a status-only wake if the session has stayed the same or advanced. With a pending unlock check, this preserves the original download until Keeper can check the copies. An unchanged encrypted or unsupported first page also suppresses another automatic transfer when the saved page report and the storage refusal agree and the app build has not changed. That pause ends on a changed window, a new build or a fresh manual sync. A previous build’s generic encryption warning alone cannot apply it.

Storage writes require a separate, fresh status with the exact STOP session. The [Chunk schema](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L39-L78) identifies audio separately from device records. Some record types are only named there. Keeper checks a narrow subset of [documented message layouts](https://github.com/sdelcore/pendant-cli/blob/1c7165976d1113707f5b73550510ee5ddfd6a89b/proto/pendant.proto#L229-L316), including text logs. A [separate firmware investigation](https://github.com/BasedHardware/omi/issues/5733) describes stalls when these pages occur among recordings.

An entropy warning can occur on a device report. Auto-free requires a complete, current batch, a single recognized device record per chunk, no audio field anywhere on that page, and an exact match of the incoming envelope to a unique verified local copy. The writer rereads and checks each copy under lock before submission. Any encrypted audio marker, malformed envelope, unsupported packetless record or ambiguous slot stops the release at or before that page. The newest 64 pages stay on the Pendant. The supervised trial, playback, interrupted-file checks and saved page classifications are unchanged. Journal diagnostics include recognized field numbers and format flags only. A diagnostic, an earlier download or a local inspection cannot replace live evidence.

## Playback research

| Project | What it offers | Decision for Keeper |
| --- | --- | --- |
| [Boswell](https://github.com/leakydata/boswell-server#spotting-tv-video-and-radio) | A per-voice media judgment that sends surrounding dialogue to an external service | Keep speech on the phone. Group suspected playback separately and preserve search. |
| [YAMNet](https://github.com/tensorflow/models/blob/master/research/audioset/yamnet/yamnet_class_map.csv) | Distinct Television and Radio labels | A candidate for a separately evaluated bundled model. No model added or downloaded. |
| [FluidAudio](https://github.com/FluidInference/FluidAudio) | Speech activity and speaker diarization | These can help separate voices. Speech alone cannot establish that a TV is playing. |
| [pendant-cli](https://github.com/MAkcanca/pendant-cli) | A batch download with raw and per-recording outputs | Separate access to saved speech from the ongoing download. Preserve the existing verified archive and storage protocol. |
| [Omi reconnect report](https://github.com/BasedHardware/omi/issues/6610) | A Bluetooth reconnect case after leaving range | Distinguish a lost link from an active transfer of already-saved pages. A restart cannot substitute for checking the saved copies. |

Keeper checks strong broadcast phrases in saved speech. For newly recognized clips it can use [Apple Sound Analysis](https://developer.apple.com/documentation/soundanalysis/) on up to three six-second excerpts from the same local recognition file. The set of [available labels](https://developer.apple.com/documentation/soundanalysis/snclassifysoundrequest/knownclassifications) varies. With no dedicated media label, an ambiguous host phrase also needs recurring production sounds. Music or applause alone does not suffice. Short inferred time windows are kept separately from a manual override. No audio, speaker name, transcript text or app history is saved in those hints.

Clear personal replies keep a mixed conversation visible, including when a host and someone in the room share one recognition segment. The English cues can miss casual dialogue, dubbed shows or other languages. A collapsed conversation remains available under **Likely playback**. The system cannot determine with certainty whether a television is switched on.

## Reproduction with synthetic data

The optional stress runs below use temporary storage. The ordinary suite uses smaller fixtures.

```sh
cd ios
PENDANT_PREVIEW_PAGES=512 swift test --package-path PendantCore --filter testColdTranscriptReader
PENDANT_RECEIPT_READS=95232 swift test --package-path PendantCore --filter testReceiptReader
KEEPER_REPLAY_TEST_PAGES=95232 swift test --package-path PendantKeeper --filter testPendingMismatchDoesNotReplayTheSameFullRangeAfterRelaunch
KEEPER_REPLAY_TEST_PAGES=95232 swift test --package-path PendantKeeper --filter testSizeLimitedCopyAvoidsRepeatedDownloadsBeforeAndAfterRelaunch
KEEPER_MATCHED_REPLAY_PAGES=95232 swift test --package-path PendantKeeper --filter testFullReplayWithTwoVerifiedCopiesRetainsTheTailAfterUnlock
KEEPER_TELEMETRY_REPLAY_PAGES=95232 swift test --package-path PendantKeeper --filter testFullReplayStartingWithHighEntropyTelemetryRetainsTheTailAfterUnlock
KEEPER_BLOCKED_REPLAY_PAGES=95232 swift test --package-path PendantKeeper --filter testTwoMatchingInterruptedCopiesDoNotClearAnAmbiguousOldestPage
```

All five replay fixtures use the in-process test radio. The first two check a pre-saved window, a lock and an interrupted copy that differs or exceeds the size limit. The automatic exchanges 20 minutes later and after an eight-hour clock jump and relaunch must be status only. A manual sync can start and no storage write is issued. With two verified copies, the third and fourth require fresh status after each simulated write, preservation of both interrupted files and a retained tail of 64 pages. The fourth begins with a text log classified as suspected encryption. The fifth requires zero writes when two sessions claim the oldest index.

The app test target renders the real shortcut and conversation rows at narrow and accessibility widths, and exercises the system sound classifier with a synthetic silent buffer. These tests establish neither TV detection accuracy in a room nor timer delivery, physical transfer speed or space reclaimed on a real Pendant.
