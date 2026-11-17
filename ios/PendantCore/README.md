# PendantCore — M0 review candidate

Swift 6 / SwiftPM library, using Foundation only. There is no executable, app,
Bluetooth transport, network client, dependency, codec library or model download.
Nothing in this package contacts a Pendant, iPhone or Limitless account.

Run on a Swift 6 Linux or Mac host:

```sh
swift test
bash Scripts/check-api.sh
```

The Linux CI workflow uses the same pinned official Swift 6.0.3 container image
tested locally. The M0 pull request shows the hosted CI results. Claude's review
is required before merge. Both commands run entirely on synthetic data.

## Boundaries

- `CommandPolicy` encodes only clock time, storage status and download-mode
  requests. Those encoders do not send anything. **ACK encoding is unavailable at
  compile time**, with no dormant encoder or enable flag. It requires an M4 code
  change and Tina's approval. The negative compiler checks also prove that a client
  cannot construct an `AckBoundary.Token`.
- The protobuf reader rejects truncated, overflowing and conflicting fields.
  Fragment reassembly supports out-of-order pieces and identical duplicate pieces;
  conflicting pieces poison that message index. Create a new reassembler for each
  connection/epoch. Exceeding its memory bounds stops processing rather than
  evicting an incomplete message silently.
- `FlashPage.raw` retains the complete StorageBuffer bytes, not just extracted
  frames. Unknown, malformed, empty and encrypted-looking pages block the boundary.
  Extraction and eligibility are separate: salvaged frames never excuse ambiguity.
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

`Archive.capture` writes the complete raw StorageBuffer before decoding. It syncs
the temporary file, renames it without replacing an existing capture, syncs the
directory, re-reads and SHA-256 verifies it, then does the same for the configured
backup and commits/fsyncs the JSONL ledger. A retry repeats the durability barriers
for an existing matching file. A storage error halts that archive instance.

`Archive.boundary` verifies the ledger still matches disk, then re-reads and hashes
every primary and backup raw file in the contiguous prefix, reparses their identity
and classification, and stops at the first gap or unsafe page. A ledger boolean
alone cannot advance it. A missing/unconfigured backup prevents advancement. A
backup path must already exist: a disappeared mount is never recreated. This checks
two destinations; it cannot prove that they are on separate physical drives.

The directory layout extends the plan's session component to prevent device/epoch
collisions. The device string is length-prefixed for an unambiguous name:

```text
raw/YYYY-MM-DD/d<length>-<device>-s<session>-e<epoch>/<index>.page
ledger/ledger.jsonl
audio/YYYY-MM-DD/HHMMSS-d<length>-<device>-s<session>-e<epoch>-<first>-<last>.ogg
quarantine/<unique-id>.page   # conflicting replay evidence; blocks all tokens
```

An identical replay is idempotent. A conflicting replay preserves the original and
the conflicting bytes and blocks after reopening too. Raw files left before a
ledger commit remain unverified until explicitly replayed through capture. A
partially written or corrupt ledger is rejected without truncating it. Temporary
files are retained on failure. Symlink paths, path traversal, overlapping backup
roots and concurrent writers are refused.

`.writer-lock` is an exclusive directory lock. A process crash or a storage failure
leaves it behind, even when the failed instance is explicitly closed;
there is deliberately no automatic stale-lock deletion. Inspect the archive,
preserve a copy and establish that no writer is running before removing that
specific lock manually. Tests simulate interruption by injected IO errors and
reopening; they do not simulate physical power loss or iPhone lifecycle behavior.

On iOS, created capture files/directories use `completeUnlessOpen`. That branch
has not been built or tested on Apple hardware in M0. Full disk, denied reads and
writes, backup loss and interrupted commits are exercised through injected failures
on Linux. Native locked-phone/file-protection validation remains a later gate.

## Audio and attribution

The Ogg muxer takes pre-encoded mono, single-frame 20 ms packets. It writes 16 kHz
input metadata and 48 kHz-clock granules (960 per packet), correct lacing, sequence
numbers, checksums and EOS. Pre-skip is zero because the pinned sources do not
establish encoder delay; original sample-accurate timing is unverified. It refuses
other frame profiles instead of guessing their duration.

The round-trip integration check uses generated silence, not any golden parser
payload or personal recording. Parser fixtures deliberately contain byte patterns
and must not be presented as playable audio. See [`../NOTICE`](../NOTICE) for full
MIT notices, pinned repositories and fixture attribution. Transcripts, transcription
and daily transcript files are M6 work and are not generated here.
