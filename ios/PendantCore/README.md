# PendantCore

Swift 6 / SwiftPM library using Foundation and platform file APIs. There is no executable, app,
Bluetooth transport, network client, dependency, codec library or model download.
Nothing in this package contacts a Pendant, iPhone or Limitless account.

Run on a Swift 6 Linux or Mac host:

```sh
swift test
bash Scripts/check-api.sh
```

The Linux CI workflow uses the same pinned official Swift 6.0.3 container image
tested locally. The pull request shows the hosted CI results. Claude's review
is required before merge. Both commands run entirely on synthetic data.

Run `swift test --filter DownloadReplayTests` for the M3 offline rehearsal.
It receives three pinned fixture pages into separate archives, interrupts the
second pass in the middle of a fragmented page, and replays the packets after
reopening the archive. It checks the page indices and SHA-256 hashes from the
files on disk. The November 20, 2026 iPhone trial confirmed on one physical
Pendant that pages survive for a second download; see
[docs/m3-iphone-trial.md](../../docs/m3-iphone-trial.md).

## Boundaries

- `CommandPolicy` encodes only clock time, storage status and download-mode
  requests. Those encoders do not send anything. Keeper's privileged storage-freeing adapter can
  submit a cumulative ACK using a live, single-use archive grant. Ordinary imports
  cannot call the encoder or construct an `AckBoundary.Token`. [Policy and integration](../../docs/keeper-storage-freeing.md)
- The protobuf reader rejects truncated, overflowing and conflicting fields.
  Fragment reassembly supports out-of-order pieces and identical duplicate pieces;
  conflicting pieces poison that message index. Create a new reassembler for each
  connection/epoch. Exceeding its memory bounds stops processing rather than
  evicting an incomplete message silently.
- `FlashPage.raw` retains the complete StorageBuffer bytes, not just extracted
  frames. Unknown, malformed, empty and encrypted-looking pages block the boundary.
  Extraction and eligibility are separate: salvaged frames never excuse ambiguity.
- A chunk whose audio record holds only `did_start_recording` (8) and/or
  `did_stop_recording` (9), each once as varint 0 or 1, is a recording boundary
  (pendant-cli `proto/flash_page.proto:32-35`). Real pages carry one as the first
  or last record of a recording beside ordinary packets. It adds no frame and does
  not make the page malformed. `FlashPage.didStartRecording` and
  `didStopRecording` report it. Until reviewed for ACK, a boundary keeps its page
  out of the narrow `.audio` class, like the status chunks real pages also carry.
  `PendantAudioData` declares packets (4) and flags (8, 9) as independent fields
  (pendant-cli `proto/flash_page.proto:23-46`; the one-field rule at :42 is about
  `Chunk`), so a record may also hold packets beside well-formed flags. Those
  packets are kept, and the flag still keeps the page out of `.audio`. Flags are
  checked before packet salvage: a duplicate flag, another wire type, a value
  other than 0 or 1, or a truncated record makes the page malformed, with or
  without packets, and that record's packets are not salvaged.
- A recorded structural failure (truncated bytes, an invalid flag, or a
  non-encrypted audio record with no packet) always classifies the page
  `malformed`. The encryption and entropy heuristics never override it.
- Omi's synthetic fixtures use a recursive TOC heuristic, including fields that
  pendant-cli labels PCM. Both pinned interpretations are cited in the code. All
  such ambiguous fixtures are **ineligible** even when their expected frames are
  recovered. The truncated outer-wrapper fixture is rejected on production RX;
  its inner frame vector is tested separately for salvage parity.
- The narrow synthetic eligibility path accepts only explicit field 4/5 audio,
  one declared packet, a recognized mono single-frame 20 ms TOC, and no unknown
  fields. This is **structural parsing, not libopus decoding**. No actual audio
  decoding or hardware protocol compatibility is claimed. Decoder validation and
  real framing confirmation must precede M4's ACK implementation.
- StorageStatus accepts both pinned layouts, whose envelopes disagree. Its values
  are not automatically connected to the archive. The caller supplies the reported
  oldest/newest indices and an explicitly established device/session/epoch scope.
  A decreasing range blocks; wrap never inherits an earlier epoch's records.

## Preservation and recovery

Capture writes the complete raw StorageBuffer to a new file with the selected
protection class. It syncs and verifies the bytes through that same handle, closes
the file, publishes it at its final path without replacement, and syncs the
directory before parsing. The chosen class defaults to
`completeUntilFirstUserAuthentication`. With `completeUnlessOpen`, use
`setProtectedDataAvailable` to pause operations which require reopening a closed
file. An already-open ledger can still commit a new page while the device is
locked. An identical replay uses the original path, even across midnight.

A kernel writer lock releases on process exit. A separate persistent fault
records corruption, failed writes and conflicting replay. Recovery streams the
valid prefix of open ledger segments and retains torn tails and pending files.
On the first open without a `ledger/.raw-layout-v2` marker, a valid route for an
uncommitted index with an absent raw page is treated as an interrupted capture.
Recovery moves the route to `recovery/interrupted-routes/` and syncs both
directories. A later replay can create a fresh route. If recovery finds a saved
raw page for that index, it rebuilds the route to the saved page instead.
Orphan raw pages remain ineligible until a matching replay. An M0 `.writer-lock`
is reported as a legacy fault because the old lock could also indicate lost
conflict evidence. Use `forEachEntry` to inspect large archives. The original
`entries` property explicitly collects a snapshot and uses memory proportional
to the number of records.

### Recover a damaged raw-layout marker

An unreadable `ledger/.raw-layout-v2` pauses opening when access is denied. Once
access returns, call `setProtectedDataAvailable(true)` or reopen the archive.
A damaged marker instead leaves the archive faulted and blocks capture.

1. Keep a copy of the archive and open the original with its usual protection
   and backup settings. Leave the damaged marker and `.fault` in place. If you
   already replaced the marker by hand after an older build recorded an integrity
   fault, restore the damaged marker from your saved copy while the archive is
   closed. Keep that copy until recovery finishes.
2. With protected data available, call `try archive.recoverRawLayoutMarker()`
   on the opened `Archive` from a local Swift utility linked against PendantCore.
   Under the archive's writer lock, recovery preserves the damaged marker and
   checks the ledger, each committed primary page, all entries under
   `ledger/locations`, and available second-copy evidence. Recovery moves routes
   from interrupted captures to `recovery/interrupted-routes/` as on the first
   open. Every remaining route must point to a regular raw page for the same
   scope and index. Recovery keeps byte-identical copies and their existing
   routes. An unrouted duplicate gets one route to the earliest day's copy.
   The committed ledger path remains authoritative, and an orphan stays
   ineligible until matching replay. Missing committed pages, invalid route
   entries, and divergent copies block recovery.
3. On success, the damaged marker is in `recovery/raw-layout-v2/<id>/marker` and
   the old fault file is in `recovery/faults/`. The archive installs a verified
   version marker before clearing `.fault`. Confirm `.ready` and inspect the
   committed history with `forEachEntry` before resuming capture. If the call
   throws, keep the evidence and close the archive before repairing it. Restore
   missing pages from a verified copy. If a route entry itself is invalid, preserve
   it outside `ledger/locations` under `recovery/` so recovery can rebuild any
   route for which it finds a valid page. Reopen the archive and retry the same
   call while it reports the marker fault.

`boundary` is an advisory checkpoint. `reverifyBoundary` starts at the supplied
oldest index and rereads the original raw pages and their second-copy evidence.
It blocks at gaps, unknown classes and absent evidence. The approved non-audio
class list is empty, and the production build has no decode attestation, so it
cannot produce an eligible audio token. A readable backup folder is supported
for tests and desktop callers. A second folder on the phone does not establish
an independent copy.

The [M4 PC receipt procedure](../../docs/m4-gated-ack-plan.md#pc-receipt-for-the-trial)
produces an authenticated version 4 receipt. The PC verifier reads and flushes
each covered page on the independent destination, flushes the directories and
records the hashes, UUID, path, OS volume identity and UTC timestamp. It
authenticates the receipt with the paired PC key and the current trial
challenge. For `rangeHash`, begin with SHA-256 of the
following UTF-8 text, including its final newline.

```text
pendant-raw-receipt-v1
<scope-directory-name>
<first-index>
<last-index>
```

For each index in ascending order, hash the previous lowercase hex hash, the
decimal index, and the page's lowercase hex SHA-256, each followed by a newline.
Import the receipt within five minutes using a synchronized clock. If the
independent destination is readable through `backupRoot` or the receipt path,
the coordinator checks its volume and marker and rereads every covered page
before submission. A PC-only destination also requires the owner to attest that
the exact snapshot is intact and will be kept through reconciliation. The
pending journal records that attestation. Trial authorization requires version
4. Version 2 imports support legacy read-back. Existing version 3 journals
can only be reconciled with live read-back or abandoned.
During raw-layout repair, the archive checks any per-page hashes left by a
version 1 import against the ledger. A mismatch keeps the archive faulted.
These legacy hashes cannot authorize an ACK.

```text
raw/YYYY-MM-DD/d<length>-<device>-s<session>-e<epoch>/<index>.page
ledger/<launch>.jsonl
ledger/index/<scope>/<index>.json
receipts/<receipt-hash>.json
audio/YYYY-MM-DD/HHMMSS-<scope>-<first>-<last>.ogg
quarantine/<unique-id>.page
conflicts/<index>-<sha256>.page
unverified/<index>-<sha256>.page
recovery/
```

`conflicts/` keeps replayed bytes that differ from the committed page, and
`unverified/` keeps in-window envelopes that could not be verified. Both are
write-once evidence. While either directory exists, `boundary` and
`reverifyBoundary` report `storageFailure`, so no ACK can cover the archive
until the owner reviews the evidence.

Linux tests cover process termination, a torn append, and file-access simulation.
M1 covers actual iOS file protection and app lifecycle. Process kills exercise
recovery from abrupt termination. Physical power-loss durability needs separate
evidence.
