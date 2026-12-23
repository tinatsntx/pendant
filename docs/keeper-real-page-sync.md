# Keeper's first real-Pendant sync

On December 2, 2026, three manual Keeper syncs with a real Pendant each ended **Incomplete** with "The Pendant stopped sending pages." Automatic sync never turned on because it needs one complete manual sync. This note records the structural evidence and the fixes. No audio was decoded, played or transcribed during the analysis.

## Status window

Status reported oldest 2799839, newest 2799856, current storage session 270026, 95232 total and 95215 free pages. That is 17 occupied slots. Each batch delivered exactly 2799839…2799855 (17 pages) with identical bytes, and never delivered 2799856. No delivered page belonged to session 270026. The pages came from sessions 270019 through 270025, so status `newest` was the page the Pendant was still writing for the current session.

Keeper had counted the window inclusively and expected 18 pages. It now reads the window from the occupied-slot count (`SyncWindow.newestIsOpen`):

| Occupied slots (total − free) | Pages Keeper expects |
| --- | --- |
| newest − oldest | oldest…newest − 1. The open page comes in a later sync. If it is sealed and delivered during this batch, Keeper archives it but does not require it. |
| newest − oldest + 1 | oldest…newest |
| neither | oldest…newest are downloaded and archived, but the sync ends **Incomplete** with a message that the counts don't agree |

A status with occupied slots but reversed or wrapped bounds starts no batch and ends with the same kind of message. It is not treated as an empty Pendant. Neither contradiction qualifies automatic sync or counts as a verified check. An automatic attempt counts it as an ordinary failure: exponential backoff spares the battery while the contradiction lasts, and the failures alert appears only after four in a row. A Pendant with no occupied slot still completes as empty.

Automatic sync skips a transfer when the Pendant was verified within 10 minutes and its status is unchanged. "Unchanged" now includes the free and total page counts, so a page sealed within the same bounds is still copied.

Saved state from earlier builds is re-read under these rules. A saved verification whose snapshot contradicts its own occupied-slot count is never "unchanged": the attempt reports the contradiction and backs off. A saved complete outcome for a contradictory status is not clean, so it neither enables nor qualifies automatic sync. Saved state decodes as before.

Older journals saved gaps that run through an open newest page. Reconciliation clips them to the stored range.

## Seven pages kept as unverified

Pages 2799840, 842, 845, 847, 850, 852 and 855 were valid StorageBuffers with the same envelope as their verified neighbors: ingest type 2, session, run, seq, index, and a flash page with timestamp, uptime and 32–76 single-packet audio chunks. Every packet had TOC `0xb8` and 37–56 bytes. The pages also carried the IMU, log, battery and storage-status chunks found on the verified pages.

Each failed page had one extra chunk whose audio record held only a bool varint: field 8 on 842, 847 and 852, near the start of a recording, and field 9 on 840, 845, 850 and 855, as the last chunk of a recording. The pinned pendant-cli schema names these `did_start_recording` and `did_stop_recording` ([flash_page.proto:32-35](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L32-L35)). `FlashPage` treated an audio record without a packet as a failed salvage and classified the whole page `malformed`. Keeper then kept it as unverified evidence and did not count it toward the window. The bytes were complete and identical across the three syncs, which rules out BLE reassembly.

`FlashPage` now recognizes a record that contains only those flags as a recording boundary. It reports the boundary through `didStartRecording`/`didStopRecording`, adds no frame, and leaves the page in the same class as its neighbors (`unverified`, because of the status chunks). The pages archive as playable primaries.

Flags are checked before any packet is salvaged. Each of fields 8 and 9 may appear at most once in a record, as varint 0 or 1. The pinned schema declares the packet (field 4) and the flags as independent `PendantAudioData` fields ([flash_page.proto:23-46](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L23-L46)); its "at most one optional field" comment is about the enclosing `Chunk`. So a record may hold packets beside a well-formed flag, as main already allowed: the packets are kept and the page archives as a playable `unverified` primary, never `.audio`. A duplicate flag, a wrong wire type, a value other than 0 or 1, or truncated bytes make the page malformed, with or without packets beside it, and that record's packets are not salvaged. Malformed pages are preserved.

A recorded structural failure always wins. Before, a page with an invalid flag could still be classified as suspected encryption when it also held an encrypted record or a high-entropy payload, and Keeper archived it as a primary. Now truncated bytes, an invalid flag, or an audio record that yields no packet where the schema expects one classify the page `malformed` before the encryption and entropy heuristics run. A page whose bytes do not parse at all is malformed too, whatever its entropy.

"Yields no packet" is a structural failure only where the schema makes it one. The pinned schema also declares PCM sample fields (1, 2, 3, 7) and int32 descriptors (`codec_type` 10, `degree_of_arrival` 12) that carry no Opus packet ([flash_page.proto:24-40](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L24-L40)). Besides an encrypted record (field 13), two packet-free shapes are therefore accepted. Each must have every field at most once and with its declared wire type:

- PCM samples with no boundary flag, optionally with descriptors.
- A boundary record whose other content is descriptors only, such as a stop flag beside `codec_type`.

On 9a1b198, a field-13 encrypted chunk beside either shape made the page `malformed`, so it stayed incomplete on every retry; main archived it as suspected encryption. It now archives as suspected encryption again, and beside ordinary packets the page is `unverified`, never `.audio`. A record with a packet field (4, 5) that yields no packet, `num_frames` (11), reserved field 6 or an unknown field still must yield a packet. A declared field with the wrong wire type makes the page malformed, as described below. So must a lone descriptor with no samples and no flag. Invalid flags stay malformed in every combination.

A boundary flag and PCM samples in one record are both declared by the schema, but no page we have seen holds them together. Keeper takes the strict reading: such a record must yield a packet, so without one the page is malformed and preserved. On af7a247, one record holding a stop flag and PCM, beside valid encryption, completed.

Every audio record is validated before any frame is taken from it. The record must parse completely, and each declared field must have its declared wire type ([flash_page.proto:24-38](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L24-L38)): bytes for 1, 2, 3, 4, 5, 6 (`reserved_1`), 7 and 13, and varint for 8 through 12. Otherwise the page is malformed and nothing in that record is salvaged. Unknown fields have no declared type; a record holding one, or reserved field 6, still must yield a packet. On e10bb85 the table left out field 6, so a varint there beside a valid field-4 packet yielded a frame, completed with no evidence and qualified automation. It is malformed now.

Where frames may come from depends on whether the record carries a boundary flag:

- A boundary record (field 8 or 9 present) yields frames only from the packet fields 4 and 5. Bytes in a PCM field never count as a packet there, even when they start like an Opus TOC. On ecabcd5, a stop flag beside 64 PCM bytes starting with `0xb8` yielded one salvaged "frame". The page completed with no evidence, alone or beside valid encryption, and qualified automation. It is malformed now.
- A record with no flag also yields frames from Omi's sample fields 1, 2, 3 and 7, with Omi's recursive TOC heuristic. Omi's golden receive vectors carry their frames in field 1, repeated, and `nested_audio_containers` nests more in field 2. This path is for unverified playback and Ogg export only. Such a page is never strict `.audio` and never eligible for an ACK. On e10bb85 this path was removed: four of the five vectors became `malformed` and left the sync incomplete, `nested_audio_containers` completed with no frames, and PendantAudio's Ogg export of the single-fragment vector failed. On 1e49a56 and now, all five are `unverified` with their frames. Real pages carry their packets in field 4.

PendantAudio's recording index caches each page's parse. The cache records `FlashPage.interpretationRevision`, which is bumped whenever the parser can read a page differently (now 2). A cache from another revision, including every cache written by 1e49a56 or e10bb85, is ignored, and the next refresh parses each local page once more through the same hash-checked read a cache miss takes. Offloaded pages are listed from their receipts and are not downloaded. Without this, an index built under 1e49a56 still listed a marker-plus-PCM recording that then failed export with `malformedPage`.

Field 13 counts as encryption only when it is well formed. The schema declares it as an `EncryptedBytes` message ([flash_page.proto:14-20, 38](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L14-L20)): `nonce` 1, `ciphertext` 2 and `authentication_tag` 3 as bytes, each at most once, and `packet_offsets` 4 as repeated int32, plain or packed. Field 13 must appear once in its record, as a length-delimited field, and parse completely as that message with a non-empty ciphertext and no other fields. Otherwise the page is `malformed`, whatever its other records hold, and that record's packets are not salvaged. On af7a247, a field 13 with the wrong wire type, or with truncated nested ciphertext, beside a valid PCM record archived as suspected encryption, reported Complete and qualified automation with no evidence. This checks structure only, not whether the payload decrypts.

## Recovering the earlier evidence

The three incomplete syncs left three saved windows for session 270026, each listing the seven boundary pages, and seven evidence files from sessions 270019…270025. Page indices count up across sessions on one recorder, so a verified primary from the same recorder can cover its index in a saved window whose status named a later session. A page from a later session than the window's status cannot fill its gap, and another recorder's pages or unverified evidence never do.

A recorder can reuse an index, and a saved window does not say which recording supplied it. So an earlier page at that index proves nothing by itself, and cross-session coverage needs positive binding to the window's own sync and recorder.

An evidence file can't provide that binding. Its name is the page index and the hash of its bytes, so it says neither which recorder delivered it nor during which sync. On af7a247 any evidence at the index whose bytes hashed to the primary bound the gap. That included a conflict file left when another recorder delivered the same bytes, and evidence from this recorder's own earlier sync.

Keeper now records provenance under `Archive/window-evidence/<sync id>/`. The sync id is also the id of the window that sync saves.

- `sync.json` marks a sync whose deliveries this build recorded. It names the sync and the recorder. Keeper writes it before it journals the window and before it requests the batch, so it is on disk even when the sync delivers no page or the app is killed after a capture. On ecabcd5 the mark came only with the first capture. A sync that delivered nothing then looked like an earlier build's, and legacy evidence cleared its gap at a reused index, also after relaunch.
- An arrival witness, `<index>-<sha256>.json`, holding the sync, the recorder, the index and the hash. It is written when a page at a unique index inside the window arrives during that sync and can't be verified.

If a later build verifies those exact bytes, the witness binds the primary to that window's gap. It binds nothing if it names another sync than the folder it sits in, names another recorder, or doesn't match its own file name. On ecabcd5 a witness didn't name its sync, so a copy in another sync's folder bound that sync's window.

Evidence kept before this build has no provenance, and the December 2 windows depend on it. The first time this build indexes the archive, it writes `window-evidence/legacy-evidence.json` with the names of every evidence file kept until then. It never rewrites that file, so evidence kept later is never legacy. Once that file is durable, Keeper also writes `legacy-evidence-migrated.json` in the archive folder, outside `window-evidence/`. If the manifest is later lost, the migration is not reopened and no evidence is legacy. On ecabcd5 a lost manifest was frozen again at the next launch, so evidence this build had kept became legacy. Legacy evidence can bind a gap only when all of these hold:

- This build never saw the window's sync. Its provenance folder is empty or missing, so the window was saved by an earlier build.
- Every evidence file at that index is legacy, sits in `unverified/`, is within the archive's 4 MiB limit, and holds exactly the primary's bytes. Keeper hashes the file's current bytes rather than trusting its name.
- No other recorder has a verified primary at that index. A conflict file at the index blocks binding, because a conflicting replay doesn't record its recorder either.

The earlier page must also still be the only capture at that index. There must be no verified primary from another session of the same recorder, and no evidence whose envelope names another session or has no readable session. Keeper checks each evidence file's size before reading it. A file over the 4 MiB limit is never read, binds nothing, and keeps the gap open because it has no readable session. On af7a247, reconciliation read and hashed such files in full.

In the December 2 state, all three windows were saved by the 62c73a2 build. Each of the seven indices holds one primary and one legacy evidence file from the same session, with identical bytes, and no conflict files. So the windows still clear. These cases keep the gap open:

- Session 1 archived page 100, then session 3's window (100–101) received only page 101. On 9a1b198, session 1's page cleared gap 100, even after relaunch; a retry then stored session 3's page 100 as new, so the phone never had it.
- The same, after another recorder delivered session 1's exact bytes over its own page 100 and left them as a conflict file.
- The same, with evidence identical to session 1's page kept during this recorder's own earlier sync. This also holds when that evidence is legacy, because this build saw session 3's sync.
- Session 3 later delivered only a corrupt page 100, as on main.

One case remains. Suppose an earlier build saved both a window and evidence identical to an earlier session's primary at a reused index, and the window's own sync never delivered that page. That evidence still binds, because nothing recorded can tell it apart from the December 2 case. Provenance closes this for every window saved from now on, including one whose sync delivered nothing.

A primary offloaded to iCloud Drive has an offload receipt that records the classification from the build that offloaded it. That build may have used looser rules, so Keeper re-checks the bytes under the current rules wherever it can:

- If a local evidence file holds the primary's exact bytes (named for its hash, and its current bytes still hash to it), that copy is re-validated, and the result decides.
- Otherwise the iCloud copy is read. If it is readable and matches the ledger hash, it is re-validated, and the result decides.
- If it is readable but fails verification (its bytes don't hash to the ledger, or the document isn't the regular, conflict-free, size-bounded file that was uploaded), it never covers. On e10bb85 that error was swallowed, so one changed byte in the cloud copy still let the receipt clear the gap.
- Only when the copy is genuinely unavailable (no iCloud store, not downloaded yet, unreadable or missing) does nothing re-check the receipt. It still covers, as before, unless this build kept unverified evidence at that index. A delivery there failed the current checks, and the receipt can't show it wasn't this page. Any other error is the archive's own and is thrown.

On ecabcd5 the receipt alone covered. So a page that 9a1b198 archived as suspected encryption, with field 13 as a varint, cleared a gap even after the Pendant delivered those bytes again and the current build rejected them. Offload exists only in the separate iCloud scheme.

A page from a later session cannot fill an earlier window, and pages from another recorder never count. A primary from the window's own session always covers its index. The next sync that archives those seven pages clears them from the three windows, whether or not the session changed. The seven evidence files stay in **Needs review**; evidence is never deleted.

## Stall timer

A page that names a single index but fails verification now counts as activity and resets the 20-second stall timer. An envelope that names several candidate indices is kept as evidence but identifies no page: it neither resets the timer nor counts toward stopping. If every expected page has arrived but some could not be verified, Keeper stops the batch immediately. A valid copy that arrives before the Pendant confirms the stop supersedes the unverified one, and the final message counts only pages still lacking a verified copy.

## Storage freeing: blocked then, shipped since

The changes described in this note did not enable storage freeing. When they were written, three rules each kept it locked on this firmware: the supervised trial accepts only `.audio` pages, and boundary and status pages are never `.audio`; it requires one occupied slot for each reported index, which an open newest page breaks; and it requires every page to belong to the current session, while real windows mix sessions. Those rules still apply to the supervised trial.

Freeing a real Pendant's backlog now works by a separate path, added on December 10, 2026 (`bdcef50`, `ee78fbb`). It accepts what real windows contain: `unverified` pages that hold audio frames, pages from earlier sessions of the same recorder, and an open newest page, which it leaves alone. It works forward from the oldest stored page, frees 32 pages first on each connection and then at most 256 at a time, and reads the Pendant's status after each step. The newest 64 pages always stay.

**Auto-free Pendant space** runs that path after a complete sync, and is off until the owner turns it on. Later changes:

- **#85** rechecks after an unlock, and rereads each local copy's bytes, checksum and identity right before freeing.
- **#89** lets the owner turn Auto-free off during an ordinary download.
- **#94** stops an interrupted write from blocking it when an identical verified copy exists, and accepts a device-status page that the completed sync copied in full.

One limit remains. Any file still in `unverified/`, `conflicts/` or `quarantine/` blocks this path, the seven files above included, until the owner clears it under **Archive → Review skipped files**. Before clearing anything, save a backup and check the copy: see [Check a backup](guide.md#check-a-backup).

This path now also waits 24 hours, with the same age records as the supervised trial's path. A record holds the phone's clock and its time since boot at the moment a copy was verified, and is tied to that exact file and its checksum. Both clocks must show a full day. After a reboot only the time since boot counts, so a reboot or a clock change can lengthen the wait but never shorten it. A replaced or restored file starts again. So does a record that could never pass, because it can't be read, has no time since boot, or is dated later than the phone's clock; Keeper verifies the copy first. A record that can't be read because the phone is locked is left alone. So is anything at a record's path that isn't a regular file; that page and everything after it stay on the Pendant. Keeper starts the wait for every copy it could free in one check, frees only the unbroken run of old-enough copies from the oldest page, and checks each page's age, bytes and checksum again under the archive lock right before each request. Page timestamps and the Pendant's clock play no part. Once the Pendant's status confirms that pages of its current recording session are gone, Keeper deletes their age records. This path checks bytes but doesn't decode audio, and its records say so; the supervised trial's path still decodes such a page before it accepts it.
