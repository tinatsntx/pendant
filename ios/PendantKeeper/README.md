# Pendant Keeper

Pendant Keeper copies recordings from an already-paired Limitless Pendant to the iPhone. It saves the original page bytes, verifies their hashes and tracks gaps in the page range the Pendant reported. A matching replay counts as already archived. Differing or unverified bytes are kept for review. Keeper copies the pages with status, batch start and batch stop. Automatic storage freeing stays locked until the owner completes the supervised trial in Archive.

- **Today** lists daily notes and AI notes. Open a day for its summary, passages and AI notes, its **Private** switch and the **Ask ChatGPT**, **Ask Gemini** and **Ask Claude** hand-offs. Tap a passage to open its recording at the matching playback offset. Search matches summaries and AI notes.
- **Recordings** groups playable audio by day. Open a recording to play, seek, change speed, share audio or transcribe, mark it **Private**, or hand its transcript to another app. Search a transcript to jump to a passage, or hand the matching passages to another app.
- **Sync** shows automatic sync settings, transfer progress, the last result and outstanding page ranges.
- **Archive** shows saved pages, evidence needing review, the transcription queue, speech model status on iOS 26, and the export to Files. **AI settings** lists the model providers and models from config, the preferred model and fallback order for Ask and Suggestions, and where text would go. Each provider's page takes an API key (kept in the iPhone Keychain for that endpoint), tests it, refreshes a discoverable model list, and shows this month's spending against the $10 budget. The activity log lists each request off the iPhone with no text. Every feature starts on the iPhone; text leaves only for a feature switched to home-network or cloud models. **Diagnostics** shows recent journal events and the synthetic storage test.

Local raw pages, the ledger, the offload index and `Assistant Library` (AI settings now; chats and kept suggestions later) in Application Support are eligible for iCloud device backup. Derived audio, transcripts, exports and the storage-freeing journal are excluded. Recognition runs on the iPhone. On iOS 26, tapping **Download speech model** asks Apple’s system service to install the language model. Viewing model status does not start the download.

## Install from Xcode

1. On the Mac, open `ios/PendantKeeper/PendantKeeper.xcodeproj` from the Keeper checkout in Xcode 26. The iPhone must run iOS 18 or later.
2. In **Xcode → Settings → Accounts**, sign in with your Apple Account. Select the **PendantKeeper** app target, open **Signing & Capabilities**, enable **Automatically manage signing** and select your team. A free **Personal Team** works for development installs and its profile expires after seven days.
3. Use `com.tinatsntx.pendantkeeper` as the bundle identifier. If Xcode says it is unavailable, choose a unique identifier under your team. Set the same team and identifier across configurations and keep them for future updates so the iPhone opens the same archive.
4. Connect and unlock the iPhone, select the **PendantKeeper** scheme and the iPhone as the run destination, then choose **Product → Run**. Follow Xcode’s trust or Developer Mode prompts if shown. **PendantKeeper-Provisioning** builds the same app with the Provisioning configuration.

## First iPhone check

1. **Sync.** Close Limitless and keep the already-paired Pendant near the unlocked iPhone. Open Keeper, go to **Sync → Sync now**, allow Bluetooth access if prompted, and select your Pendant. Keep Keeper in the foreground.
2. **Check coverage.** Watch the received page count, rate and estimated time. In **Last sync**, look for **Complete** or **Partial — sync again to continue**. For a partial result, check **Still to download**, **Outstanding pages from saved windows**, and the counts kept for review. In **Archive**, outstanding evidence appears under **Needs review**.

   The Pendant's status can name, as its newest page, the page it is still writing. When the free-page count shows that page is not yet stored, Keeper expects only the stored pages, ending one index before it. A later sync collects that page after the Pendant seals it, and a page sealed during the batch is archived without blocking completion. When the counts match the full reported range, Keeper expects every reported page. When they match neither reading, or the bounds are reversed while slots are occupied, Keeper reports that the status doesn't agree and the sync stays incomplete; it never counts as complete or empty.

   Pages that open or close a recording carry a recording-boundary record with no audio packet. Keeper archives them as ordinary playable pages. A page that names a single index but fails verification is kept byte for byte for review and counts as activity, so the stall message appears only when the Pendant really stops sending. When every expected page has arrived but some could not be verified, Keeper stops at once and reports how many.
3. **Play.** Open **Recordings**, choose a recording with a recognizable spoken passage, and tap **Play**. Check that the displayed day and the sound match the recording.
4. **Transcribe and search.** On iOS 26, open **Archive → Speech model**. If offered, tap **Download speech model** once and keep the view open until it reports installation. An already-installed model is ready. Return to the recording, tap **Transcribe** and wait for the transcript. If the analyzer is unavailable, use the on-device recognition button when offered and allow speech recognition if prompted. Tap a segment and press **Play**. Then use **Recordings → Search**, enter a word you heard, tap the result and press **Play**. Both jumps should begin at the selected passage.
5. **Export to the PC.** Open **Archive → Export archive** and wait for the destination folder to appear. An archive containing only evidence offers **Export evidence only**. In **Files → On My iPhone → Pendant Keeper → Exports**, copy the entire dated folder to external storage for the PC. Alternatively, connect the iPhone to the Mac, open **Finder → iPhone → Files → Pendant Keeper**, copy **Exports**, and transfer the dated folder to the PC.
6. From the repository on the PC, run the verifier against the dated folder that contains `export-manifest.json`. Replace the example paths below. Keep the report directory outside the copy.

   ```powershell
   python archive_verify.py scan "D:\Keeper\copied-export" --out "D:\Keeper\verification-report"
   python archive_verify.py check-copy "D:\Keeper\copied-export\export-manifest.json" "D:\Keeper\copied-export"
   ```

   Look for **PASS**. Keep the export and report together for reference. The archive export includes raw pages, ledger, journal, manifests and any review evidence. Use the recording’s share controls for playable audio.

   Interrupted writes are copied byte for byte under `recovery/pending/` and checked against the export manifest. If an older Keeper recorded a receipt without a corresponding evidence file, `recovery/unconfirmed-evidence-receipts.json` lists it. The verifier reports Finder’s `.DS_Store` and `._*` files as ignored during scan and copy checks.

## Automatic sync

Complete **Sync now** once with the paired Pendant. Keeper then turns **Automatic sync** on and asks for local notification permission. An upgrade recognizes a completed sync in the existing journal and preserves an explicit Off setting. **Sync now** remains available at any time the engine is idle.

Keeper remembers the selected recorder and asks iOS to reconnect when it comes back into range. Launching Keeper, returning to the foreground, unlocking after a storage pause, and an iOS background refresh can also start a check. While iOS gives it execution time, Keeper aims to check every 20 minutes. It also requests an opportunistic refresh roughly every 30 minutes. **Next expected** shows the policy time. iOS may wake Keeper later.

Each attempt checks the recorder’s status. If the same recorder reports the same session and page range within ten minutes of a verified sync, Keeper skips the transfer. A changed range can sync immediately. At 75% full the interval drops to ten minutes, and at 90% it drops to five. Local alerts mark threshold crossings. The Pendant’s used percentage can stay high until a storage-free request is eligible and confirmed.

Keeper allows one transfer at a time. It writes the journal before starting a batch, stops on a stall or expiration, and requires the original recorder’s matching downloads-off reply. After an interruption it attempts cleanup on a fresh link. An unresolved gate or a full iPhone archive needs attention in **Sync**. Automatic failures retry after 5, 10, 20, 40, 80, then 120 minutes, with a local alert after the fourth consecutive failure. **Daily audio summary** is optional and defaults to off. It schedules a local 9 p.m. notification with the number of minutes newly archived that day.

An automatic check that never reaches the Pendant is not a failure. That covers a search or connection timeout, iOS reporting that the connection request timed out, or background time that ends, before any connection is made. **Sync** shows **Pendant not in range** with the time of that check. Keeper keeps its reconnect request with iOS and waits the normal interval before its next timed check. It does not add a retry delay or send a failure alert. When the Pendant comes back into range, iOS completes the reconnect request and wakes Keeper, which starts a sync from that wake. iOS decides when that happens and how much background time Keeper gets.

While a storage-free request is waiting to be checked against its recorder, that check comes before any sync. A wake starts it at most once every five minutes. Like a sync, an automatic check also waits for a retry delay from a real failure, and Keeper times its next check for the later of the two. **Sync now** checks at once. Both searches need the same minimum window. Keeper reads its remaining background time once for each wake. If less than about 16 seconds are left, there are under five seconds to search after the time reserved for a safe stop. Keeper then starts neither search and records nothing. The next timed check and the five-minute storage check are not pushed back. It keeps that wake in memory and honors it the next time it runs with enough time, such as when the Pendant returns, when you open Keeper or at a background refresh. A wake is used up only when a search starts, or when Bluetooth is off or not allowed, which is a failure. A background refresh that ends early drops only its own wake, not one that is still waiting, such as for the archive to open. If iOS ends Keeper before then, the wake is lost, and the next launch starts its own check.

Out-of-range checks never delay the return sync or the check that starts when Keeper opens. A retry delay from a real failure still applies to both. These still count as failures: Bluetooth off or not allowed for Keeper, any other connection error such as a pairing or encryption error, and a Pendant that connects but never becomes ready, errors, stalls, fails verification or leaves the downloads-off gate unresolved.

## Hand-offs, Private marks and Shortcuts

**Private.** A day or recording marked Private stays on this iPhone: it is never handed to another app, returned by a Shortcut, or sent to a model off the iPhone. A day is marked for exactly the hours listed under it when you turned the switch on, so travelling to another time zone neither uncovers nor changes it; marking the same date while it is listed in another zone adds those hours too. A transcript is also Private when any part of the audio it was made from falls in a marked day's hours, from its start, through silence and passages that run past midnight, to its end. A recording's mark covers exactly that recording's audio, so it keeps covering the same audio when Keeper joins it with an earlier recording after a missing page arrives, and after a long recording is split it never marks the other part. Turning a recording off removes only that recording's audio from the marks; turning off the last recording of a session also clears an older mark that ran on to the end of that session. Turning a day off removes only the mark you made for it as listed; a mark made while the date was listed in another time zone stays, and the switch's note names that zone. While a day is marked and Keeper is still checking newly synced recordings, hand-offs and Shortcuts stop with "Keeper is still checking new recordings. Try again in a moment." A Shortcut that has to start Keeper waits for it to open its archive first. If a transcript or, while a day is marked, the archive changes between preparing the text and handing it over, Keeper does not hand it over: the hand-off sheet prepares the text again, and a Shortcut stops so you can run it again. A switch you turn on counts at once. If saving it fails, the switch goes back off and says "Private wasn't saved"; the recording stays protected until Keeper closes, so turn it on again.

**Ask ChatGPT, Gemini or Claude.** On a day, a recording or search results, choose an app. The sheet takes an optional question, shows how many recordings and passages, the word and character counts, how many Private items stay behind, and whether the text had to be cut (the cap is 50,000 words), and previews the text (the preview cannot be copied; use **Share…**, which checks the text first). **Share…** opens the system share sheet: choose the app there, or choose **Copy** and paste into it. Keeper checks the text again at the moment the app you chose (or Copy) takes it: if a Private mark, a transcript or the archive changed since the text was prepared, nothing is shared, and Keeper asks you to check the text and share again. AI notes cannot be selected or copied either. The app answers under your own subscription. Keeper makes no network request for a hand-off and never uses any app's sign-in. None of these apps documents a way for another app to open it with text, so Keeper cannot pick the app for you; whether it appears in the share sheet depends on that app.

**Shortcuts.** Keeper adds two actions to the Shortcuts app. Both need this iPhone unlocked (an unlocked Apple Watch is not enough), run on the iPhone and never return Private text.

- **Get Keeper transcripts**: today, a date, a date range (up to 31 days) or matching a search, optionally with daily notes. Each recording is headed with its date, time and Keeper recording ID. When there is nothing to return, the action stops with a message. Before it gives a shortcut any text, Keeper asks you, showing the dates or search and how many passages and recordings, unless **Let Shortcuts get transcripts without asking** is on (see below). Just before it returns, it checks the text against your Private marks once more.
- **Save AI result to Keeper**: text, with an optional date (today if empty), title and source (shown as "AI note · from ChatGPT"). It appears on that day in Today and is found by Today's search. AI notes are never handed off.

**Automatic round trips.** **Archive › AI settings › Shortcuts › Let Shortcuts get transcripts without asking** is off by default. While it is off, every run of Get Keeper transcripts, including one in a personal automation set to Run Immediately, stops to ask you before it returns text, so an automation cannot export transcripts without you seeing it. Turn it on for automations that should run unattended; the shortcut can then pass transcripts to other apps without asking. Private days and recordings are left out either way.

Example automation, nightly (Shortcuts › Automation › Time of Day, 22:00, Run Immediately; turn on Let Shortcuts get transcripts without asking for it to run without a prompt):

1. **Get Keeper transcripts** · Transcripts: Today.
2. **Text**: "What did I promise people today, and what should I follow up on?" followed by the Keeper transcripts variable.
3. **Ask ChatGPT** (the ChatGPT app's own Shortcuts action, if your ChatGPT app offers it) with that text. Use the Gemini or Claude app's action instead if that app offers one.
4. **Save AI result to Keeper** · Text: the ChatGPT response · Title: "Nightly review" · Source: "ChatGPT".

If the third-party app has no Shortcuts action, end the shortcut after step 2 with **Share** or **Copy to Clipboard** and paste it in yourself. On a day with no transcripts, or only Private ones, step 1 stops the automation and nothing is sent.

## Freeing Pendant storage

In **Archive → Pendant storage**, check that iCloud Backup is on for this iPhone, that Keeper is included, and that the device backup has completed. Keeper verifies file eligibility. iOS manages backup completion.

Complete a sync and allow 24 hours for the verified copies to age. **First storage-free trial** asks for confirmation before permanently freeing up to 32 eligible pages. Keep Keeper open for the trial. It retains the newest 64 pages, reads fresh recorder status, and downloads the remaining window to verify the result. With the default preference, passing the trial turns on **Automatic storage freeing**. It can free up to 128 eligible pages after a complete sync. Turn the toggle off to stop future automatic submissions.

A pending request is checked against the original recorder after any interrupted batch has stopped. Keeper does not resend that request. If Keeper reports an anomaly, read its notice in Archive before considering another supervised trial.

## Recording storage on the iPhone

Archive shows original audio on this iPhone and in iCloud Drive. Keeper trims the least recently used derived audio when its cache exceeds 1 GB or free space falls below 2 GB. The two Personal Team schemes keep raw recordings on the phone.

The **PendantKeeper-iCloud** scheme requires an Apple Developer Program team, an associated iCloud Documents container, and iCloud Drive enabled on the phone. Its default offload age is 30 days. Set an age from 7 to 365 days in Archive. Keeper re-hashes the Drive page and manifest, checks that iOS has uploaded both, and syncs a local receipt before removing the phone copy. Downloading a recording verifies its hash again. The Drive document then holds its original audio.

The regular export lists Drive originals by path and hash. **Complete export with iCloud audio** downloads and verifies the originals before publishing the export. Recording storage maintenance runs after sync and during a power-and-network background opportunity. A pending or unconfirmed Pendant deletion holds raw-page offload.

## Automatic transcription and daily notes

After a manual or automatic sync commits, Keeper checks for new or changed recordings and requests time on external power. Opening an existing archive also checks for unfinished work. iOS chooses when to run it. Keeper transcribes the oldest pending recordings first with an installed on-device speech engine. **Archive → Automatic transcription** shows the queue count, last run, and any engine or recording error. If speech permission is needed, open a recording and start a manual transcription to answer the prompt.

Keeper saves each finished recording and retries unfinished work on a later charging opportunity. If iOS prevents reading protected pages while locked, Keeper checks again after unlock. A manual transcript counts for the same recording revision and queues its day for a summary. When a recording grows, it becomes eligible again. **Today** groups passages by their recorded local date, including across midnight. Daily notes use Apple’s on-device Foundation Models when available and fall back to an extract of the day’s passages. Search the notes in **Today**, or search passage text from **Recordings**.

## Day-one checks

1. Keep Keeper installed, leave Limitless closed, and check that **Automatic sync** is on after the first manual completion. Confirm the displayed storage percentage and the last result.
2. Leave Keeper using the Home gesture and lock the phone normally. When you next open Keeper, check **Last automatic sync**, **Last sync**, and any missing ranges. Keeper stops an active transfer when file protection changes. A later check can use an already-open archive while its protected files are accessible. If iOS prevents a write or readback, Keeper waits for unlock. After restarting the phone, unlock it once.
3. When the Pendant has been out of range and returns, check that new audio eventually appears in **Recordings**. If the app was force-quit from the app switcher, open it again. Bluetooth must be on, and Keeper needs Bluetooth permission. Check **Settings → General → Background App Refresh**. Low Power Mode can disable refresh and delay the next check.
4. If Keeper shows a recovery warning, keep the original recorder nearby and follow the recovery steps below. On a full iPhone, free space and tap **Retry after freeing space**. Check **Archive** and play a new recording before relying on unattended capture.
5. After syncing a spoken recording, check **Archive → Automatic transcription**, connect the iPhone to power, and leave Keeper using the Home gesture. At a later check, look for a new **Last run** time and a smaller queue. If an engine is unavailable, follow the speech-model or permission steps under **First iPhone check** and check again after a charging opportunity.
6. In **Today**, open the recording’s day, read the summary, tap a recognizable passage, and press **Play**. Verify that playback starts at the words you selected. Open **Recordings → Search** and check the same passage there.

## If sync stops midway

Relaunch Keeper with the original Pendant nearby and the iPhone unlocked. Keeper reads its journal and attempts to stop a possibly active batch on a fresh connection. If the warning persists, tap **Stop interrupted sync**. **Check on a fresh connection** requests the recorder’s status. If asked to identify the original recorder, select it only if you recognize it. Once Keeper confirms downloads are off, tap **Sync now** again. It verifies pages already saved and shows any ranges still outstanding. After a storage error, free space and use **Retry after freeing space**.

## Verification limits

The simulator exercises sync, interruption, storage faults and export with synthetic data. An unsigned generic iOS build checks device compilation and networking linkage.

### Networking builds

The default build has `KEEPER_AI_NETWORK = YES`: the AI networking module, `PendantModelsTransport`, is linked, and the build phase runs `Scripts/check-ai-network-linkage.sh`, which fails if any other linked object or bundled library imports a networking API, if the permitted object is not `$BUILT_PRODUCTS_DIR/PendantModelsTransport.o` holding only that module's symbols, or if CFNetwork or another networking library is linked. Both builds also run `Scripts/check-network-sources.sh`, which fails runtime lookups (`NSClassFromString`, `dlsym`, `dlopen`, `objc_getClass`, `NSSelectorFromString` and similar) and networking class names in any source outside `PendantModels/Transport`. The build without AI networking compiles that module empty and runs the original `Scripts/check-network-linkage.sh`, which allows no networking at all:

```sh
xcodebuild -project PendantKeeper.xcodeproj -scheme PendantKeeper -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project PendantKeeper.xcodeproj -scheme PendantKeeper -destination 'generic/platform=iOS' -xcconfig Config/NoAINetwork.xcconfig CODE_SIGNING_ALLOWED=NO build
bash Scripts/test-network-linkage-checks.sh   # the linkage checks on synthetic executables, and the source scan on synthetic sources
```

Setting `KEEPER_AI_NETWORK = NO` without the xcconfig still links the module's network code, so the original check fails the build. All three Info.plists declare `NSLocalNetworkUsageDescription` and `NSAllowsLocalNetworking`, for a model server on the owner's Mac; iOS asks for local-network permission on first use. Cloud endpoints must use https.

### Owner-run AI check

Not covered by tests, which never contact a provider: with a real key entered in AI settings, open each provider in AI settings and tap **Send test prompt**, which streams one fixed synthetic sentence and shows the reply. Do this for Claude, for OpenAI, and for Ollama on the Mac (`OLLAMA_HOST=0.0.0.0 ollama serve`, with the `mac` provider's `baseURL` set to the Mac's address in `providers.user.json`), allowing the local-network prompt when iOS asks. Check that "Test key" lists models, the activity log shows each request with tokens and cost, and removing a key stops the provider from being chosen. A signed install with your team, actual Pendant transfer and recovery, real audio playback, speech model installation and recognition, charging-task delivery and expiration, daily notes and passage alignment by ear, locked or background operation, and the phone-to-PC export round trip still need an owner-run check.
