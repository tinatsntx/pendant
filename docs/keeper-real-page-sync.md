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

Older journals saved gaps that run through an open newest page. Reconciliation clips them to the stored range.

## Seven pages kept as unverified

Pages 2799840, 842, 845, 847, 850, 852 and 855 were valid StorageBuffers with the same envelope as their verified neighbors: ingest type 2, session, run, seq, index, and a flash page with timestamp, uptime and 32–76 single-packet audio chunks. Every packet had TOC `0xb8` and 37–56 bytes. The pages also carried the IMU, log, battery and storage-status chunks found on the verified pages.

Each failed page had one extra chunk whose audio record held only a bool varint: field 8 on 842, 847 and 852, near the start of a recording, and field 9 on 840, 845, 850 and 855, as the last chunk of a recording. The pinned pendant-cli schema names these `did_start_recording` and `did_stop_recording` ([flash_page.proto:32-35](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/flash_page.proto#L32-L35)). `FlashPage` treated an audio record without a packet as a failed salvage and classified the whole page `malformed`. Keeper then kept it as unverified evidence and did not count it toward the window. The bytes were complete and identical across the three syncs, which rules out BLE reassembly.

`FlashPage` now recognizes a record that contains only those flags as a recording boundary. It reports the boundary through `didStartRecording`/`didStopRecording`, adds no frame, and leaves the page in the same class as its neighbors (`unverified`, because of the status chunks). The pages archive as playable primaries.

Flags are checked before any packet is salvaged. An audio record either holds packets and no flag, or holds only fields 8 and/or 9, each once, as varint 0 or 1. The pinned schema does not say a flag may share a record with packets, and the real pages never did, so a flag beside a packet makes the page malformed. So do an invalid flag value, a duplicate flag, a wrong wire type, other fields or truncated bytes. Malformed pages are preserved, not salvaged.

## Recovering the earlier evidence

The three incomplete syncs left three saved windows for session 270026, each listing the seven boundary pages, and seven evidence files from sessions 270019…270025. Page indices count up across sessions on one recorder, so a verified primary from the same recorder now covers its index in any saved window, whatever session the window's status named. A page from a later session than the window's status cannot fill its gap, and another recorder's pages or unverified evidence never do. The next sync that archives those seven pages clears them from the three windows, whether or not the session changed. The seven evidence files stay in **Needs review**; evidence is never deleted.

## Stall timer

A page that names a single index but fails verification now counts as activity and resets the 20-second stall timer. An envelope that names several candidate indices is kept as evidence but identifies no page: it neither resets the timer nor counts toward stopping. If every expected page has arrived but some could not be verified, Keeper stops the batch immediately. A valid copy that arrives before the Pendant confirms the stop supersedes the unverified one, and the final message counts only pages still lacking a verified copy.

## Storage freeing remains blocked

These changes do not change ACK eligibility. Boundary and status-chunk pages are never classified `.audio`, so `AckBoundary` blocks them as `unsafePage`. `StorageFreeingStatus` still requires one occupied slot for each reported index, so it refuses an open-newest status. `StorageFreeingBatch` still requires every page to be `.audio` and to belong to the status session, but real windows mix historical sessions. The unverified evidence files from the earlier syncs also block every boundary until they are reviewed. Each of these conditions independently keeps storage freeing locked on this firmware.
