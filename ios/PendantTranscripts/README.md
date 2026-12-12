# PendantTranscripts

Local transcription, playback seek points, and search for Pendant Keeper. Both library products deploy to iOS 18 and macOS 15 or later and build with the OS 26 SDKs in Xcode 26. Use a local 16 kHz mono PCM WAV for predictable frame counts and seek times. Other files, including AAC in M4A, depend on AVAudioFile decoder support. An empty read within one source packet of the reported file end counts as EOF. An earlier empty read raises an error.

## Add to Pendant Keeper

Add `ios/PendantTranscripts` as a local Swift package in Xcode and link `PendantTranscripts` and `PendantTranscriptsUI` to the app target. In a Swift package manifest under `ios/PendantKeeper`, declare `.package(path: "../PendantTranscripts")` and add both products to the app target's dependencies.

Add the following entry to the **host app's** Info.plist.

```xml
<key>NSSpeechRecognitionUsageDescription</key>
<string>Transcribe your Pendant recordings on this device so you can search and replay them.</string>
```

The package reads existing files. The on-device analyzer on OS 26 transcribes them without a speech-recognition permission prompt. If transcription uses the legacy recognizer, the package checks its authorization and requests permission when needed. The legacy path selects an on-device-capable locale from Apple's supported list, preferring the requested locale, then a same-language equivalent, then US English.

Create one shared `TranscriptStore` for a writable directory under the app's private storage. Choose the time zone for daily exports when creating the store. The default is the app's current time zone at initialization.

```swift
import Foundation
import PendantTranscripts

func makeTranscriptStore() throws -> TranscriptStore {
    let support = try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask,
        appropriateFor: nil, create: true
    )
    return try TranscriptStore(directory: support.appending(path: "PendantTranscripts"))
}
```

Pass a stable recording ID shared by the audio library, transcript store, and playback routes. Pass the recording's original start date and keep the audio URL readable through transcription. A detail view can load the saved transcript, then replace it when a new transcription is saved. The host owns playback and error presentation for its initial load.

```swift
import PendantTranscripts
import PendantTranscriptsUI
import SwiftUI

struct RecordingTranscriptPanel: View {
    let recordingID: String
    let recordingStart: Date
    let audioURL: URL
    let store: TranscriptStore
    let seek: (TimeInterval) -> Void

    @State private var transcript: Transcript?
    @State private var loadError: String?

    var body: some View {
        VStack {
            TranscribeButton(
                audioURL: audioURL, recordingID: recordingID,
                recordingStart: recordingStart, store: store
            ) { saved in
                transcript = saved
                loadError = nil
            }
            if let loadError {
                Text(loadError)
            }
            TranscriptView(recordingID: recordingID, transcript: transcript, seek: seek)
        }
        .task(id: recordingID) {
            loadError = nil
            do {
                let saved = try await store.transcript(for: recordingID)
                try Task.checkCancellation()
                transcript = saved
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { loadError = error.localizedDescription }
            }
        }
    }
}
```

Embed `TranscriptSearchView` in the host's navigation stack. Its callback gives the recording ID and the offset in seconds from the beginning of the audio. Route to that recording, load its player item, and seek once playback is ready.

```swift
NavigationStack {
    TranscriptSearchView(store: store) { recordingID, offsetSeconds in
        openRecording(recordingID, at: offsetSeconds)
    }
    .navigationTitle("Transcript Search")
}
```

For a host-managed action, call `OnDeviceTranscriber(locale:).transcribe(audioURL:recordingID:recordingStart:progress:)` in a task. Save the `.transcribed(transcript)` case with `try await store.save(transcript)` and display the reason from `.unavailable(reason:)`. The progress callback can arrive off the main actor. Cancel the task to stop recognition. The built-in button manages the task, cancellation, save, and status display. It cancels when the view disappears or the recording changes. The system permission prompt may stay open until the user responds.

## Speech engines

- On iOS and macOS 26 or later, `SpeechAnalyzer` streams audio to `SpeechTranscriber` after an installed-asset check for the requested locale. Progress follows streamed audio, with completion reported once results are final.
- The fallback is `SFSpeechRecognizer` with on-device capability checked and on-device recognition required on every request. It processes 55-second windows with two seconds of overlap and stitches matching boundary words. Progress advances as windows complete.
- If neither local engine can run, the result is `.unavailable(reason:)`. Permission denial also returns a reason. Audio and recognition failures throw.
- `OnDeviceTranscriber(locale:allowsEnglishFallback:)` and `TranscriptionLocale` choose the language. The default `allowsEnglishFallback: true` keeps the US English fallback above. A language the owner chose passes `false`: the analyzer accepts only a model in that language (any region), the legacy recognizer only same-language locales, and otherwise the result is `.unavailable(reason:)` naming the language. `onDeviceRecognizerStatus` reports, without prompting, whether the legacy recognizer can run for that language or why not; `OnDeviceRecognizerStatusView` shows it.
- `OnDeviceTranscriber.automaticQueue(store:language:)` resolves each recording's `TranscriptionLocale`. Before any export, the queue checks every pending recording's own language, once per distinct language. A recording whose language has no installed engine is skipped with its reason in `lastFailure`, uses no attempt and stays queued, while the rest of the run continues. The run reports `engineUnavailableReason` only when nothing pending can be served. Such recordings don't count toward `needsCharging()`, so the host refreshes the queue when an engine may have become available.

2026-12-02 — Tina approved a user-initiated download of Apple's on-device speech model via AssetInventory (performed by iOS). The app itself still contains no network code; WhisperKit, if ever used, keeps download: false.

On OS 26, **Download speech model** requests the model for the current or specified locale, falling back to US English if that locale is unsupported. With `SpeechModelStatusView(locale:allowsEnglishFallback: false)` it requests only that language's model and otherwise says the model is unavailable. The button shows Apple's installation progress and provides a cancel action. If the on-device recognizer is available, the user can transcribe without downloading. After installation, the next transcription uses the analyzer. Opening a recording or checking model status only reads the inventory.

The package cancels its installation task when the controls disappear or the scene enters the background. After a user requests a model, the operating system manages the transfer and may retry a failed attempt. [Apple's installation behavior](https://developer.apple.com/documentation/speech/assetinstallationrequest/downloadandinstall()).

Embed `SpeechModelStatusView()` in Archive or Settings inside an `if #available(iOS 26, macOS 26, *)` check. To disable installation in both package products, set `speechAssetSettings` to `[]` in `Package.swift`. This removes `PENDANT_ALLOW_SPEECH_ASSET_INSTALL` while retaining recognition with installed engines.

## Storage and search

`TranscriptStore` writes one atomic JSON file per recording ID under `recordings/`. It generates the daily `transcripts/YYYY-MM-DD.md` files in the configured time zone, using the absolute start time of each passage. Passages that begin after midnight appear on the next day. The SQLite FTS5 index returns literal phrase matches with a snippet and the offset of the passage where each match starts. Recognition timestamps set the seek precision.

For recordings that omit silent gaps from the audio, pass the recording's offset-to-date mapping to `try await store.save(transcript, wallClockAt: dateAtAudioOffset)`. The optional `wallClockAt` argument on `TranscribeButton` accepts the same closure. The store saves the mapped start date of each passage in JSON and uses it for its Markdown timestamp and calendar day, including after a rebuild. Playback and search continue to use audio offsets. A passage without a mapped date uses `recordingStart + startOffset`, including in older saved transcripts.

Use the generated Markdown files as exports. The store rewrites them from JSON on updates and rebuilds. `try await store.rebuild()` recreates both projections, including after manually restoring JSON. A save interrupted after JSON commits is replayed on the next search or save. Retrying a save for the same ID replaces the previous transcript. Store files contain the text of recordings, so the host's archive protection and backup settings should cover the entire directory.

### Full disk and kills (issue #37)

Every write survives a full disk (ENOSPC) or a kill at any step:

- A transcript or summary JSON is replaced by one atomic rename, so it is the old file or the new one. The search index changes in SQLite transactions.
- `.transcript-projections` is removed before a write and written back only after every projection is current. An interrupted write is finished by a rebuild on the next read or save.
- `rebuild()` fills `transcript-search.sqlite3.rebuild` beside the current index and swaps it in with one rename. A failed rebuild removes the partial file. Leftovers from an earlier rebuild are removed first. When free space for important writes (which counts space the system can purge) is under the readable current index's size plus 8 MiB, the rebuild is refused with `fileWriteOutOfSpace` and the stamp is left as it was. With no readable index there is nothing to carry over, so the rebuild is always tried.
- A rebuild keeps the current index's words for any recording whose JSON is missing, no longer decodes, or names another recording. Recordings are listed by scanning the old index's table and their words read by row, so damage to its UNIQUE index hides none of them. A recording whose own row is damaged or truncated loses only its words; the others are kept, including those listed before damage partway through the table. Kept recordings are listed in the `carried_over` table, with no days and no source revision. Search finds them, and they never feed a day, a note or an export. Automatic transcription treats them as untranscribed. It replaces a missing file, or a damaged one (not UTF-8, not JSON, or naming another recording), with the new transcript, unless the file changed since the queue read it. A damaged file is first moved, unchanged, to `recordings-damaged/<name>.<digest>.json`; if the move fails, nothing is saved. Nothing reads that folder, and the store never removes it. JSON this build can't decode, such as a record from a newer build, is never replaced.
- A record that can't be read right now (locked, protected, an I/O error) stops the rebuild, and the rebuild is tried again later. A truncated, damaged or non-SQLite index can't be read back, so the rebuild works from the JSON alone. Bytes that aren't UTF-8 are refused before decoding.
- While a rebuild can't finish, reads and saves use the current index and the stamp stays missing. Search keeps working on a full disk. After a failure the store retries only after two minutes, when free space has grown by 1 MiB, or when `rebuild()` is called.
- After a write really fails because the disk is full (a save, a summary, the queue's status file, or a rebuild partway through), `AutoTranscriptionQueue.needsCharging()` asks for no charging wake until free space grows by 1 MiB or a save or rebuild succeeds. The wait doesn't end on a timer. The wait and the rebuild retry both measure bytes actually free (not purgeable space), so readings of different kinds are never compared. A status write that succeeds doesn't end the wait: it fits in a few hundred bytes, and the queue writes its status right after a save fails. A rebuild refused up front for lack of room doesn't start a wait, because saves on the current index may still fit. SQLite's full-disk errors count, including an I/O error with ENOSPC underneath, and a failure to create a file while less than 1 MiB is actually free (SQLite then usually reports ENOENT, not ENOSPC).

`StoreFaultTests` injects a full disk and a kill (a copy of the library) at every write step of each operation, including relaunching from a kill's leftovers and a real hot journal. After a relaunch it checks that every committed word is still found and that search rebuilds from JSON. `FullVolumeParityTests` repeats the writes on a small real volume that runs out of space, beside a copy of `main`'s store. The `PendantTranscripts` workflow runs both on macOS.

## Automatic transcription and daily notes

`AutoTranscriptionQueue` accepts an immutable recording snapshot and an async `exportWAV(recordingID)` closure. It compares each recording's ID, start, duration and revision with the saved source metadata, then recognizes pending recordings oldest first. The app adapter uses the public page range, page count and audio duration to detect growth. PendantAudio keeps its content digest package-scoped, so a same-size replacement with identical page metadata requires the host to supply a different revision.

The queue checks installed speech engines and existing authorization before export. A failed recording stays queued while later recordings can proceed. Cancellation, including task expiration, stops active work. Each completed recording's source revision is committed in its transcript JSON. The next run restarts an interrupted recording from its beginning. Transcripts written before source revisions were recorded receive one automatic refresh. `auto-transcription.json` stores the backlog count, last attempt, unavailable reason and most recent recording failure.

`DailySummarizer` groups passages by their mapped wall-clock day. It uses a fresh local model session for each bounded input and recursively combines partial notes. When the system model is unavailable or generation fails, the extractive engine selects keywords, representative sentences, explicit decisions, action items and identifiable names. Apple documents model availability and session context limits in its [Foundation Models guide](https://developer.apple.com/documentation/foundationmodels/generating-content-and-performing-tasks-with-foundation-models).

Each generated `transcripts/YYYY-MM-DD.md` starts with a `## Summary` section, the engine name and the day's note, followed by timestamped passages. `summaries/YYYY-MM-DD.json` stores the note with a fingerprint of its source passages. A changed day immediately drops its stale note from Markdown and search. The next processing run regenerates it. `searchSummaries(_:limit:)` returns matching days, and `transcriptDay(_:)` returns the note and playback offsets. SQLite and Markdown can both be rebuilt from the saved JSON.

## Conversation cards (Phase 2a)

`PendantConversations` splits each day into conversations and keeps a title, a short summary and topic rows for each in `Assistant Cache/conversations.sqlite3`, beside `Transcript Library`. It reads transcripts through `TranscriptStore`'s read API only and writes nothing else.

- `ConversationSegmenter` splits a day's passages (as `daySnapshot` groups them) where speech stops for 10 minutes, where a recording starts 2 minutes or more after the previous one ended on the wall clock, at 2 hours, and where privacy changes.
- `ConversationGenerator.run(until:)` writes the cards on charge: Apple's on-device model through `PendantModels` when available, otherwise a deterministic extractive writer. It keeps cards whose source fingerprint still matches, never generates while a sync batch runs, stores each card as it is written (so a busy day progresses run by run) and each finished day whole, and leaves the cache untouched while the Private marks cannot be judged. Each day starts by storing its Private cards and removing cards of conversations that no longer exist or with text from a now-Private recording; `ConversationCache.removeCards(nowPrivateUnder:)` does the same as soon as a mark is saved. Each card and day commit rolls back if the privacy epoch moved since its last check, so a mark saved in between never leaves text behind. A model that is busy gets extractive notes that a later run replaces; an error a retry cannot fix (an unsupported language, a context too long) is final. `ConversationChargeRun` decides when the charging run starts card work and when it asks for another run.
- `ConversationCardReader.cards(for:)` returns a day's cards in time order, each `.ready`, `.generating`, `.notGenerated` or `.private`. Notes are shown only for passages that match their fingerprint now, and a Private conversation never returns text.
- The cache is rebuildable: another version or a damaged file is rebuilt, a deleted one is rebuilt on the next run. `ConversationCacheFaultTests` runs the issue #37 full-disk and kill faults against it; the workflow attaches a second small volume for its real full-disk test.

## Conversation cards on Today (Phase 2b)

Today shows each listed day's conversation cards above the day's existing content (Keeper's AI notes and Private control, the daily note and the passages), in the same pager, with pull-to-sync, the date picker and the day swipe unchanged.

- `PendantTodayListing.TodayCardFeed` (pure, tested on Linux in `PendantKeeper/Tests/TodayCardFeedTests.swift`) decides what a day page shows: one row per card with its time range and duration; a written card's title, summary and topic rows, with a plain line saying whether Apple's on-device model wrote the notes or they were picked from the transcript; a Private card's time and duration only. While a Private mark is being changed, or the marks cannot be read or cannot judge (a stale privacy index), every row shows time and duration only and none is labelled Private; Today reads again until they can. The day's passages stay listed until every card has notes, then fold behind an "All passages" row; they are never removed.
- `PendantTranscriptsUI.TodayCardsLoader` reads the cards through `ConversationCardReader.cardsAndCacheState(for:)`. A cache that exists but cannot be opened or read (a locked iPhone, a lock held past the timeout) gives no cards, and Today shows its content from before cards. Today never writes cards and never asks for a charging run.
- Tapping a card plays from its first passage; a topic row plays from the passage where its topic first comes up. `TodayCardsTests` runs the feed end to end against the cache.

## To-dos (Phase 4a-1)

`PendantConversations` also pulls to-dos on charge, after the cards (`TodoGenerator`, `TodoChargeRun`). It reads each day as the cards do, keeps only the passages the shared source check allows now, sends all of them in chunks to Apple's on-device model (or, without one, takes the action-item sentences of the extractive engine the daily notes use, `ExtractiveActionItems`), checks every item by hand, and stores the suggestions through PendantAssistant's `TodoStore` (`assistant.sqlite3` in Keeper). It never reads the daily notes and never writes transcripts. `TodoPrivacy.removeSuggestionsNowPrivate` removes undecided suggestions from a recording marked Private. `TodoGeneratorTests` runs it end to end over a real store; see §16 of [keeper-ai-design.md](../../docs/keeper-ai-design.md).

## Morning recap and scheduled prompts (Phase 4b-1)

`PendantConversations` also writes the morning recap and scheduled prompts on charge, after the to-dos, and when Keeper opens (`RecapGenerator`, `RecapChargeRun`). Each run due reads its covered day as the to-dos do, keeps only the passages the shared source check allows now and that started before the run was due, and writes one history entry through PendantAssistant's `RecapStore`, rewriting it when a late transcript changes the day. It never reads the daily notes and never writes transcripts. `RecapPrivacy.removeTextNowPrivate` removes entry text drawn from a recording marked Private. `RecapGeneratorTests` runs it end to end over a real store; see §18 of [keeper-ai-design.md](../../docs/keeper-ai-design.md). `TranscriptSearchView` can open with words already in its field (`query:`), which Keeper's Recaps use for a scheduled prompt no model answered (§19).

## Keeper app integration

The app delegate owns `KeeperAutomation`, which shares one `KeeperMedia`, transcript store and transcription coordinator for the open archive across foreground and background launches. The coordinator checks the index on archive open, unlock, each committed sync, and each manual transcript save. The manual button uses `KeeperAutoTranscription.input(recording).source` to mark the same recording revision as the queue. Its `onCommitted` callback schedules follow-up even if the user leaves the recording during the save.

Keeper submits the external-power processing request when there is work. The handler awaits the shared archive on a cold launch and passes a five-minute deadline to `runCharging(deadline:)`. An earlier system expiration cancels the same task. The handler reports completion once after the work returns. The coordinator requests another opportunity for interrupted or outstanding work.

`TodayView` and transcript search both open `RecordingDetailView` with the passage’s audio offset. `AutoTranscriptionStatusView` reads from the same store in Archive. The Keeper README includes the owner’s day-one checks for charging, daily notes and playback.

## Verification

Run the following from `ios/PendantTranscripts`.

```sh
swift build && swift test
xcodebuild -scheme PendantTranscripts-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath build/DerivedData -parallel-testing-enabled NO test
```

The suite uses a fake transcriber and synthetic data to verify round-tripping, daily ordering, recovery, search and seek offsets, overlap stitching, conversion, and cancellation. The macOS capability probe checks the `en_US` engine and asset status without prompting for authorization.
