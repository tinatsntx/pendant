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

2026-12-02 — Tina approved a user-initiated download of Apple's on-device speech model via AssetInventory (performed by iOS). The app itself still contains no network code; WhisperKit, if ever used, keeps download: false.

On OS 26, **Download speech model** requests the model for the current or specified locale, falling back to US English if that locale is unsupported. The button shows Apple's installation progress and provides a cancel action. If the on-device recognizer is available, the user can transcribe without downloading. After installation, the next transcription uses the analyzer. Opening a recording or checking model status only reads the inventory.

The package cancels its installation task when the controls disappear or the scene enters the background. After a user requests a model, the operating system manages the transfer and may retry a failed attempt. [Apple's installation behavior](https://developer.apple.com/documentation/speech/assetinstallationrequest/downloadandinstall()).

Embed `SpeechModelStatusView()` in Archive or Settings inside an `if #available(iOS 26, macOS 26, *)` check. To disable installation in both package products, set `speechAssetSettings` to `[]` in `Package.swift`. This removes `PENDANT_ALLOW_SPEECH_ASSET_INSTALL` while retaining recognition with installed engines.

## Storage and search

`TranscriptStore` writes one atomic JSON file per recording ID under `recordings/`. It generates the daily `transcripts/YYYY-MM-DD.md` files in the configured time zone, using the absolute start time of each passage. Passages that begin after midnight appear on the next day. The SQLite FTS5 index returns literal phrase matches with a snippet and the offset of the passage where each match starts. Recognition timestamps set the seek precision.

For recordings that omit silent gaps from the audio, pass the recording's offset-to-date mapping to `try await store.save(transcript, wallClockAt: dateAtAudioOffset)`. The optional `wallClockAt` argument on `TranscribeButton` accepts the same closure. The store saves the mapped start date of each passage in JSON and uses it for its Markdown timestamp and calendar day, including after a rebuild. Playback and search continue to use audio offsets. A passage without a mapped date uses `recordingStart + startOffset`, including in older saved transcripts.

Use the generated Markdown files as exports. The store rewrites them from JSON on updates and rebuilds. `try await store.rebuild()` recreates both projections, including after manually restoring JSON. A save interrupted after JSON commits is replayed on the next search or save. Retrying a save for the same ID replaces the previous transcript. Store files contain the text of recordings, so the host's archive protection and backup settings should cover the entire directory.

## Automatic transcription and daily notes

`AutoTranscriptionQueue` accepts an immutable recording snapshot and an async `exportWAV(recordingID)` closure. It compares each recording's ID, start, duration and revision with the saved source metadata, then recognizes pending recordings oldest first. The app adapter uses the public page range, page count and audio duration to detect growth. PendantAudio keeps its content digest package-scoped, so a same-size replacement with identical page metadata requires the host to supply a different revision.

The queue checks installed speech engines and existing authorization before export. A failed recording stays queued while later recordings can proceed. Cancellation, including task expiration, stops active work. Each completed recording's source revision is committed in its transcript JSON. The next run restarts an interrupted recording from its beginning. Transcripts written before source revisions were recorded receive one automatic refresh. `auto-transcription.json` stores the backlog count, last attempt, unavailable reason and most recent recording failure.

`DailySummarizer` groups passages by their mapped wall-clock day. It uses a fresh local model session for each bounded input and recursively combines partial notes. When the system model is unavailable or generation fails, the extractive engine selects keywords, representative sentences, explicit decisions, action items and identifiable names. Apple documents model availability and session context limits in its [Foundation Models guide](https://developer.apple.com/documentation/foundationmodels/generating-content-and-performing-tasks-with-foundation-models).

Each generated `transcripts/YYYY-MM-DD.md` starts with a `## Summary` section, the engine name and the day's note, followed by timestamped passages. `summaries/YYYY-MM-DD.json` stores the note with a fingerprint of its source passages. A changed day immediately drops its stale note from Markdown and search. The next processing run regenerates it. `searchSummaries(_:limit:)` returns matching days, and `transcriptDay(_:)` returns the note and playback offsets. SQLite and Markdown can both be rebuilt from the saved JSON.

## Wire the Keeper app

1. In `ios/PendantKeeper/PendantKeeper.xcodeproj/project.pbxproj`, add a `PBXFileReference` for `KeeperAutoTranscription.swift` (type `sourcecode.swift`, `sourceTree = "<group>"`) under the `App` group ending in `008`. Add one `PBXBuildFile` referencing it and put that build ID in the **PendantKeeper** target's `PBXSourcesBuildPhase.files` ending in `015`. Use two unused object IDs. Xcode's **Add Files to PendantKeeper** with the existing file and only the app target selected makes these entries. The app already links the required local package products.
2. When `SyncEngine.library` opens, create one `KeeperMedia(library:)` for that archive at app scope. Pass that instance to Recordings, Daily Notes and the coordinator. Move the tab-local creation out of `RecordingsTab.prepare()`. Recreate the media and coordinator together if the archive changes. Background launches must initialize them without opening the Recordings tab.
3. Construct and retain `let auto = try KeeperAutoTranscription(media: media, requestCharging: submitChargingRequest)` on the main actor. Supply a synchronous throwing `submitChargingRequest()` that schedules the automation owner's existing `BGProcessingTaskRequest`, using its registered identifier, `requiresExternalPower = true`, and `requiresNetworkConnectivity = false`. The automation owner handles submission errors and coalesces pending requests for its identifier.
4. After each successful sync has committed its archive writes, call `try await auto.scheduleIfNeeded()`. Also call it when opening an existing archive to pick up migrated transcripts, and after a manual transcript save when no sync follows. This refreshes the audio index and requests a charging run if recordings or days are pending. Pass `sourceRevision: KeeperAutoTranscription.input(recording).source` into the existing manual `TranscribeButton` to record the same revision as the queue.
5. Inside `KeeperAutomation.onChargingProcessing`, run `try await auto.runCharging(deadline: deadline)` in the task the BG handler owns. Supply an absolute `Date` for the app's processing budget. Set `BGProcessingTask.expirationHandler` to cancel that same task. Await its completion, then have the BG owner call `setTaskCompleted(success:)` exactly once for the entire hook. A thrown expiration, cancellation or processing error means the run did not finish. The coordinator requests another charging opportunity for interrupted or outstanding work.
6. In a navigation stack, use `TodayView(store: store, onSelectPassage: openRecording)`, where `openRecording` takes a recording ID and audio offset in seconds. Use the same playback route as transcript search. A direct day route can use `DailySummaryView(day: "2026-12-01", store: store, onSelectPassage: openRecording)`. Place `AutoTranscriptionStatusView(store: store)` in Archive or Settings. All three views observe the shared store.

## Verification

Run the following from `ios/PendantTranscripts`.

```sh
swift build && swift test
xcodebuild -scheme PendantTranscripts-Package \
  -destination 'platform=iOS Simulator,name=iPhone 17e' \
  -derivedDataPath build/DerivedData -parallel-testing-enabled NO test
```

The suite uses a fake transcriber and synthetic data to verify round-tripping, daily ordering, recovery, search and seek offsets, overlap stitching, conversion, and cancellation. The macOS capability probe checks the `en_US` engine and asset status without prompting for authorization.
