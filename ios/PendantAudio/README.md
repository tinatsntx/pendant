# PendantAudio

Local Swift package for iOS 18 and macOS 15. The only package dependency is the sibling `../PendantCore` package.

## Wire into Pendant Keeper

In `ios/PendantKeeper/PendantKeeper.xcodeproj`, add `ios/PendantAudio` as a local package and link its `PendantAudioUI` product to the app target. Link `PendantAudio` as well if the app calls the indexing or export API directly. For a SwiftPM target, add `.package(path: "../PendantAudio")` and the corresponding product dependencies. A macOS target that imports these products needs a macOS 15 deployment target.

Pass the same open `Archive` instance the app uses for storage. The archive owner should keep that instance open while the recordings library is visible. If the app already supplies a `NavigationStack`, insert `RecordingsView` directly into it.

```swift
import Foundation
import PendantAudioUI
import PendantCore
import SwiftUI

struct KeeperRecordingsScreen: View {
    let archive: Archive

    var body: some View {
        NavigationStack {
            RecordingsView(
                archive: archive,
                derivedRoot: URL.cachesDirectory.appending(path: "PendantKeeperAudio")
            )
        }
    }
}
```

The list indexes on first appearance and supports pull to refresh. It groups recordings by local day and displays archive issues. The detail view prepares an M4A for playback and sharing and can prepare an Ogg Opus file on request. On iPhone, pressing Play activates a spoken-audio playback session so recordings are audible in Silent mode. Pausing, reaching the end, or leaving the detail view releases the session and lets other audio resume. The package takes an open `Archive` because opening a new one can create ledger files and requires a writer lock.

## Index and export API

```swift
import PendantAudio

let index = try RecordingIndex(archive: archive, derivedRoot: derivedRoot, maximumGap: 30)
let snapshot = try index.refresh()
if let recording = snapshot.recordings.first {
    let m4a = try index.exportM4A(recording)
    let wav = try index.exportWAV(recording, sampleRate: 16_000)
    let ogg = try index.exportOgg(recording)
}
```

Call `refresh(progress:)` and the export methods off the main actor. They are synchronous and can throw. The optional refresh callback reports the number of verified ledger entries examined. The snapshot contains recordings newest first and a list of issues, including issues in scopes with no playable audio. Each `Recording` gives its ID, scope, page range, start date, encoded duration, page count, and neighboring issues.

For a transcript search hit, present `RecordingDetailView(recording: recording, index: index, initialOffset: hitOffset)`. Supply seconds from the beginning of the exported audio. The view seeks when playback is ready and waits for the user to press Play. Changing the offset on the same detail seeks again. Finite offsets are clamped to the playable range. Omit the offset to open at the beginning. Switching recordings or receiving a longer revision clears the previous player and share links.

A recording joins consecutive audio pages within a single device, session, and sequence epoch when their timestamps are nondecreasing and at most `maximumGap` seconds apart. The default is 30 seconds. An hour of encoded audio or an hour between the first and next page timestamps starts another recording. A page that straddles the encoded-duration limit contributes packets to both recordings. The ID stays the same while the first scope, page index, and packet offset stay the same. Audio duration excludes time between packets and uses 20 ms per packet. The index reports missing ranges between known ledger indices, unreadable or hash-mismatched pages, malformed pages, identity mismatches, suspected encryption, and unsupported packet profiles. Diagnostic and empty pages break runs.

The derived directory must be outside the archive. The JSON index caches previously SHA-256-verified page metadata and checks each current ledger digest and raw file identity on refresh. New or changed files go through a fresh hash and parse. PCM exports reverify source pages when generating a file and process them one at a time. Ogg uses PendantCore's muxer on the packets from one bounded recording. Exports are published atomically and keyed by the recording's packet ranges and source hashes. The app can clear its derived directory to reclaim space. Preserve any exports the user wants to keep in their chosen destination.

`RecordingsView` creates the index and resolves its directory paths during background refresh. Refresh uses 128-page checkpoints keyed by device, session and epoch. It keeps a bounded number of decoded batches in flight and rechecks source file stamps on every scan. A completed refresh retires the older shared checkpoints and monolithic index. Interrupted scans can reuse completed batches.

For transcript timestamps and day bucketing, pass seconds from the start of the exported audio to `recording.wallClockDate(atAudioOffset:)`. Each page supplies its own wall-clock anchor. For example, if a page contributes 0.7 seconds of audio and the next page starts 12 seconds later, audio offset 0.7 maps to the start of that second page. Use the resulting date with the desired calendar and time zone. The end offset maps to the end of the final slice. Positions outside `0...recording.duration` and nonfinite values return `nil`. Exports concatenate the source packets across page gaps.

## Imported Ogg Opus playback

Phase 6a-3 plays Ogg Opus that Keeper imported from a Limitless export (§22 of [keeper-ai-design.md](../../docs/keeper-ai-design.md)). These files come from another encoder, so none of the Pendant assumptions below apply: every length comes from each packet's TOC byte and each page's granule position.

- `OggOpusStream.scan(_:)` reads an `OggOpusByteSource` (a byte count and bounded random reads, with no URL or path) one page at a time and checks it in full before anything plays: the capture pattern, version, flags and CRC of every page, lacing across pages, OpusHead (version 0.x, mapping family 0, one or two channels, pre-skip, output gain), OpusTags, consecutive page numbers in one logical stream, packet lengths from RFC 6716 and granule positions that match the packets, with a start offset only on the first audio page and end trimming only on the last. Chained or multiplexed streams, other mapping families, missing end markers, unsafe clock offsets, damage and streams longer than four hours are refused with fixed messages (`OggOpusError`). It records a seek point at least every second.
- `OggOpusPCMReader` decodes with Apple's Opus decoder (`AVAudioConverter`) to 48 kHz Float32 from any position: it starts at a seek point at least 80 ms (RFC 7845 pre-roll) before the position, drops the pre-roll and pre-skip, and stops at the end trim. A packet Apple rejects becomes silence and the decoder restarts; when more than a quarter of the packets (and more than two) fail, decoding stops. It holds one packet, an 11,520-frame scratch buffer and the chunk being filled, and writes no file.
- `OggOpusPlayer` (`@MainActor`, `@Observable`) prepares a source off the main actor, then plays, pauses, seeks, skips and stops it on an `AVAudioEngine` player node with at most three chunks of about half a second queued. Nothing plays until `play()`. Every prepare, seek, pause and stop takes a new ticket, so late results from an earlier one are dropped and two streams never overlap. An interruption, a lost route or an audio reset pauses it and it never resumes by itself; `suspend()` is for the app leaving the screen or the iPhone locking. Positions count the decoder's output from the seek point, so they aren't matched to wall-clock times.

`OggOpusStreamTests` and `OggOpusPlayerTests` build synthetic streams in the test (`OggOpusFixture.swift`): stand-in packets for layout and timing, and a 440 Hz tone from Apple's Opus encoder for real decoding, which must come back non-silent at 440 Hz with no concealment. They cover 10, 20 and 60 ms packets, changes of packet length within one stream, stereo gain, TOC lengths, pre-skip and end trim, continued packets, bounded and short reads, refusals, seek points and pre-roll, decoding from a position, cancellation, and the player with a stand-in output: no auto-play, the three-chunk limit, pause and resume, seeking while playing with stale completions, a later prepare winning, fixed failure messages, suspension and pauses that never resume. No sound is played and no audio hardware is used.

## Opus profile and test coverage

Pendant pages are expected to contain mono, single-frame 20 ms Opus packets with a nominal 16 kHz input rate. The archive index accepts the same TOC bytes as `PendantCore.OggOpus.mux` (`0xb8`, `0x78`, `0xf8`). A hash-verified page that `FlashPage` classifies as `.unverified` can still be indexed for playback when it has matching identity, a timestamp, and compatible salvaged packets. This supports the ambiguous audio layout in PendantCore's golden fixture. Indexing and export do not grant deletion eligibility. A compatible TOC is a structural check, and Apple's decoder can still reject damaged packet contents.

M4A uses AAC at 16 kHz. WAV uses mono 16-bit PCM at 16,000 or 22,050 Hz. The decoder drains buffered output with up to eight silence packets and an end-of-stream signal as needed. It trims excess frames and pads any remaining shortfall to the exact encoded duration.

Use `exportM4AResult(_:)` or `exportWAVResult(_:sampleRate:)` for an `AudioExportResult` containing the file `url` and the count of `concealedPackets`. Each rejected source packet occupies 20 ms of silence. A partially playable clip tolerates one lost packet or up to 25% of its packets, whichever is greater. A wholly damaged clip fails. Archive read and integrity errors still fail the export. The URL-only export methods remain available. Ogg preserves the original Opus packets with PendantCore's muxer and its zero pre-skip convention. Original encoder delay is unknown.

On the tested system, Apple's encoder emitted TOC `0x48` at 16 kHz. The round-trip test feeds those packets directly to the decoder. The PCM export test also encodes the generated 16 kHz tone with a 48 kHz Opus clock to obtain compatible packets. The Ogg test uses PendantCore's existing synthetic golden fixture and checks the resulting bytes against its muxer. Decoder behavior with real Pendant recordings and the playback controls or share sheet on a physical iPhone still need hands-on verification.
