# Pendant Keeper

Pendant Keeper copies recordings from an already-paired Limitless Pendant to the iPhone. It saves the original page bytes, verifies their hashes and tracks gaps in the page range the Pendant reported. A matching replay counts as already archived. Differing or unverified bytes are kept for review. Keeper copies the pages with status, batch start and batch stop. Automatic storage freeing stays locked until the owner completes the supervised trial in Pendant › Archive.

Keeper has five tabs: **Today**, **Ask**, **Reminders**, **Recordings** and **Pendant**. Sync and Archive, which were tabs of their own, are now the two halves of the Pendant tab, switched at its top; the screens themselves are unchanged.

- **Today** lists daily notes and AI notes. Open a day for its summary, passages and AI notes, and its **Private** switch. Tap a passage to open its recording at the matching playback offset. Search matches summaries and AI notes. Pull the list down to sync (the same sync as **Sync now**, only when it could start). **Go to Date** opens any day directly; on a day's page, swipe sideways or use the arrows to move one day earlier or later. A day without transcribed recordings says so. At the top, **Ask about your recordings** starts a chat, recent chats reopen theirs, and **Starred** lists starred passages: each one's time and text, or its time only when its recording is Private now, or its time and "Changed since you starred it". Tap a star to play from it.
- **Ask** answers questions about your recordings on this iPhone (Apple's on-device model on iOS 26 with Apple Intelligence). Chats are listed newest first with their date and first question; swipe to delete one (Keeper asks first). An answer streams in with numbered citations; tap one to play its passage. **Stop** keeps the answer so far, marked stopped, and **Retry** asks a stopped, failed or unsaved question again. The chip at the top always says where answers are written ("On device · <model>"). Choose the days (all days, today, the last 7 or 30 days, one day or a range) and a person named in the text. An empty chat offers starter questions and **Summarize…** templates. With no model here, Ask says why and lists the passages that match, each playable. The mic dictates on this iPhone only and is off, saying why, where on-device recognition isn't available. Ask text can't be selected, copied or shared.
- **Reminders** lists to-dos. While the iPhone charges, Keeper reads the day's recordings on this iPhone and lists what sounds like a to-do under **Suggested**, each with **Accept** and **Dismiss**; the tab's badge counts the suggestions waiting. Accepted to-dos are grouped by when they are due (Overdue, Today, Tomorrow, later days, No date), each with a done checkbox; **Done** is a collapsed section where a tap undoes. Pick **All** or one list at the top. **New** adds your own to-do with its list and an optional due date and time. Tap a to-do for its details: edit its words, list and due date (or clear it), accept, dismiss, mark it done or not done, or delete it (Keeper asks first). Its details show where it was heard, with a play button that opens the recording there; the words heard show only while that part of the recording reads as it did ("Source changed" otherwise) and isn't Private (its time only then). **Lists** creates, renames and deletes lists; deleting one moves its to-dos to Keeper's own list, which can't be deleted. With Apple's on-device model unavailable, a note says Keeper uses a simpler method. To-do text can't be selected, copied or shared, and nothing goes to Apple Reminders.
- **Recordings** groups playable audio by day. Open a recording to play, seek, change speed, share audio or transcribe, or mark it **Private**. Search a transcript to jump to a passage. **Stars** lists the recording's passages: tap one to play it, or its star to keep it in Today's Starred list.
- **Pendant › Sync** shows the Pendant's battery (from the standard Battery Service) and signal strength while it's connected, "—" otherwise, then automatic sync settings, transfer progress, the last result and outstanding page ranges.
- **Pendant › Archive** shows saved pages, storage freeing and its trial, iCloud recording storage, evidence needing review, the transcription queue, speech model status on iOS 26, and the export to Files. **AI settings** lists the model providers and models from config, the preferred model and fallback order for Ask and Suggestions, and where text would go. Each provider's page takes an API key (kept in the iPhone Keychain for that endpoint), tests it, refreshes a discoverable model list, and shows this month's spending against the $10 budget. The activity log lists each request off the iPhone with no text. Every feature starts on the iPhone; text leaves only for a feature switched to home-network or cloud models. **Diagnostics** shows recent journal events, refused status replies, storage-freeing notices that were not shown as alerts, and the synthetic storage test.
- **About**, at the bottom of Pendant › Archive, shows the app name, version, build, commit and build time. For a GitHub Actions build, the build is the run number. A build made on the Mac shows **Local build** as its commit. Touch and hold the version line, or tap **Copy**, to paste it into a bug report.

Local raw pages, the ledger, the offload index and `Assistant Library` (AI settings, Ask chats and stars, to-dos and their lists) in Application Support are eligible for iCloud device backup. Derived audio, transcripts, exports and the storage-freeing journal are excluded. Recognition runs on the iPhone. On iOS 26, tapping **Download speech model** asks Apple’s system service to install the language model. Viewing model status does not start the download.

## Install and update

Every build of Pendant Keeper, from the Mac or from GitHub Actions, is the same app: bundle ID `com.tinatsntx.pendantkeeper.sideload`, named Pendant Keeper. The project sets both, and the IPA workflow checks them and fails if a build has anything else. Only after that check does it rename test builds to **PK TEST**. Never change the bundle ID: the recordings on the phone belong to the app with that ID.

On the owner's phone, install and update only through Signulous:

1. In GitHub Actions, open the latest **Keeper IPA** run on main and download the **Pendant-Keeper-unsigned-ipa** artifact. Its file is named `Pendant-Keeper-<version>-<run>-<commit>-unsigned.ipa`.
   Install only from runs on main titled **Install: Pendant Keeper build …**, never a file starting with `TEST-` (test builds from pull requests or manual runs on other branches, which show as **PK TEST** on the home screen).
2. Unzip it in Files, then upload the extracted `.ipa` to Signulous and install it. This updates the installed app in place, as long as Signulous signs it with the same account as the copy already on the phone. **If iOS refuses the update, keep the installed app. Don't delete it, because deleting erases its recordings. Ask for help instead.**
3. **Archive → About** shows the version, the run number as the build, and the commit.

iOS accepts an update only when it is signed by the same account as the installed copy. The phone's app is signed by Signulous, so a build made on the Mac must also go through Signulous. Installing straight from Xcode over the cable signs the app with a different account, and iOS refuses the update.

To put a Mac build on the phone, make an unsigned IPA the same way the workflow does, then upload it to Signulous. Run this from `ios/PendantKeeper` with Xcode 26. It stops at the first failed step. It also stops before packaging if the build isn't `com.tinatsntx.pendantkeeper.sideload` named "Pendant Keeper", because that build would install as a second app. **Archive → About** shows that build's commit as **Local build**.

```sh
(
set -euo pipefail
out="${TMPDIR:-/tmp}/PendantKeeperIPA"
rm -rf "$out"
xcodebuild archive -project PendantKeeper.xcodeproj -scheme PendantKeeper -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -archivePath "$out/PendantKeeper.xcarchive" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
  ENABLE_USER_SCRIPT_SANDBOXING=NO
app="$out/PendantKeeper.xcarchive/Products/Applications/PendantKeeper.app"
id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app/Info.plist")
name=$(/usr/libexec/PlistBuddy -c "Print :CFBundleDisplayName" "$app/Info.plist" 2>/dev/null || true)
if [ "$id" != "com.tinatsntx.pendantkeeper.sideload" ] || [ "$name" != "Pendant Keeper" ]; then
  echo "Stopped: this build is \"$name\" ($id). It must be \"Pendant Keeper\" (com.tinatsntx.pendantkeeper.sideload), or it installs as a second app. Undo the local change and build again." >&2
  exit 1
fi
find "$app" -name _CodeSignature -type d -prune -exec rm -rf {} +
rm -f "$app/embedded.mobileprovision"
mkdir -p "$out/ipa/Payload"
cp -R "$app" "$out/ipa/Payload/"
test -f "$out/ipa/Payload/PendantKeeper.app/Info.plist"
(cd "$out/ipa" && zip -qry ../Pendant-Keeper-local-unsigned.ipa Payload)
unzip -tqq "$out/Pendant-Keeper-local-unsigned.ipa" 'Payload/PendantKeeper.app/Info.plist'
echo "Ready for Signulous: $out/Pendant-Keeper-local-unsigned.ipa"
)
```

Upload the `.ipa` it prints to Signulous. The same rule applies: if iOS refuses the update, keep the installed app, don't delete it, and ask for help.

### Developing in Xcode

Run from Xcode (**Product → Run**) only on a simulator or a separate test device, never on the owner's phone. Open `ios/PendantKeeper/PendantKeeper.xcodeproj` in Xcode 26. Devices must run iOS 18 or later. For a test device, select your team under **Signing & Capabilities** with **Automatically manage signing**. A free **Personal Team** works, and its profile expires after seven days. **PendantKeeper-Provisioning** builds the same app with the Provisioning configuration.

Never edit the project's bundle ID. If your team can't use `com.tinatsntx.pendantkeeper.sideload` on a separate test device, give that build a different ID on the command line only, for example `xcodebuild -project PendantKeeper.xcodeproj -scheme PendantKeeper -destination 'platform=iOS,name=<test device>' -allowProvisioningUpdates DEVELOPMENT_TEAM=<your team> PRODUCT_BUNDLE_IDENTIFIER=<your test ID> build`, then install it with `xcrun devicectl device install app`. Never commit that ID, and never package that build for the owner's phone. The recipe above refuses it.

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

## Private marks, transcripts and Shortcuts

**Not in this release: sending transcripts to other apps.** This version of Keeper does not hand transcripts to ChatGPT, Gemini or Claude, has no Share or Copy for transcript text, and has no Shortcuts action that returns transcripts. Their privacy design is still under review, so they are switched off (`KeeperFeatures.transcriptExport`) rather than shipped half-checked: no screen or Shortcuts action offers them, and each step that would release text refuses as well. Requests to models off the iPhone treat every recording as Private, as before. Private marks, transcripts, search, AI notes and Ask on the iPhone work as usual. Export returns in a later release ([issue #32](https://github.com/tinatsntx/pendant/issues/32)). Audio sharing from a recording and the Files export of the archive are unchanged.

**Private.** A day or recording marked Private stays on this iPhone: it will never be handed to another app, returned by a Shortcut, or sent to a model off the iPhone once those arrive. A day is marked for exactly the hours listed under it when you turned the switch on, so travelling to another time zone neither uncovers nor changes it; marking the same date while it is listed in another zone adds those hours too. A transcript is also Private when any part of the audio it was made from falls in a marked day's hours, from its start, through silence and passages that run past midnight, to its end. A recording's mark covers exactly that recording's audio, so it keeps covering the same audio when Keeper joins it with an earlier recording after a missing page arrives, and after a long recording is split it never marks the other part. Turning a recording off removes only that recording's audio from the marks, nothing else. An older mark that runs on to the end of a session keeps covering the recordings after the one you turned off, so each stays Private until you turn it off itself. If the marks are full, the change is not saved and Keeper says so. Turning a day off removes only the mark you made for it as listed; a mark made while the date was listed in another time zone stays, and the switch's note names that zone. A switch you turn on counts at once. If saving it fails, the switch goes back off and says "Private wasn't saved"; the recording stays protected until Keeper closes, so turn it on again.

**Saving transcripts works as before.** Transcripts, daily notes and search are saved exactly as in the previous version, including its weakness: if the iPhone runs out of space, or Keeper is stopped, while a transcript is being saved or search is being rebuilt, search can stop working until it is rebuilt, and words that were only in search can be lost. A fix is planned ([issue #37](https://github.com/tinatsntx/pendant/issues/37)). Keep some free space on the iPhone.

**Not in this release: Shortcuts.** This version of Keeper adds no actions to the Shortcuts app, including **Save AI result to Keeper**; they are switched off with sending transcripts to other apps (`KeeperFeatures.shortcuts`) and return in a later release. AI notes already saved stay on this iPhone and in its iCloud device backup (they are kept in `Assistant Library`), show in Today and are found by Today's search, and are never handed to another app.

## Freeing Pendant storage

In **Archive → Pendant storage**, check that iCloud Backup is on for this iPhone, that Keeper is included, and that the device backup has completed. Keeper verifies file eligibility. iOS manages backup completion.

Complete a sync and allow 24 hours for the verified copies to age. **First storage-free trial** asks for confirmation before permanently freeing up to 32 eligible pages. Keep Keeper open for the trial. It retains the newest 64 pages, reads fresh recorder status, and downloads the remaining window to verify the result. With the default preference, passing the trial turns on **Automatic storage freeing**. It can free up to 128 eligible pages after a complete sync. Turn the toggle off to stop future automatic submissions.

A pending request is checked against the original recorder after any interrupted batch has stopped. Keeper does not resend that request. If Keeper reports an anomaly, read its notice in Archive before considering another supervised trial.

Until storage freeing is in use, a storage-freeing lock or rejected page does not raise an alert. Storage freeing is in use once a supervised trial has passed or was started in this session, a storage-free request awaits its status check, or any recorder has confirmed an earlier request. The last condition is app-wide: a confirmed request from any recorder counts, not only the selected one. The **Automatic storage freeing** preference alone does not count: it is on by default and frees nothing before a trial passes. The notice still appears in **Archive → Pendant storage** and is listed in **Archive → Diagnostics**.

## Recording storage on the iPhone

Archive shows original audio on this iPhone and in iCloud Drive. Keeper trims the least recently used derived audio when its cache exceeds 1 GB or free space falls below 2 GB. The two Personal Team schemes keep raw recordings on the phone.

The **PendantKeeper-iCloud** scheme requires an Apple Developer Program team, an iCloud Documents container associated with the app’s bundle ID, and iCloud Drive enabled on the phone. Its default offload age is 30 days. Set an age from 7 to 365 days in Archive. Keeper re-hashes the Drive page and manifest, checks that iOS has uploaded both, and syncs a local receipt before removing the phone copy. Downloading a recording verifies its hash again. The Drive document then holds its original audio.

The regular export lists Drive originals by path and hash. **Complete export with iCloud audio** downloads and verifies the originals before publishing the export. Recording storage maintenance runs after sync and during a power-and-network background opportunity. A pending or unconfirmed Pendant deletion holds raw-page offload.

## Automatic transcription and daily notes

After a manual or automatic sync commits, Keeper checks for new or changed recordings and requests time on external power. Opening an existing archive also checks for unfinished work. iOS chooses when to run it. Keeper transcribes the oldest pending recordings first with an installed on-device speech engine. **Archive → Automatic transcription** shows the queue count, last run, and any engine or recording error. If speech permission is needed, open a recording and start a manual transcription to answer the prompt.

Keeper saves each finished recording and retries unfinished work on a later charging opportunity. If iOS prevents reading protected pages while locked, Keeper checks again after unlock. A manual transcript counts for the same recording revision and queues its day for a summary. When a recording grows, it becomes eligible again. **Today** groups passages by their recorded local date, including across midnight. Daily notes use Apple’s on-device Foundation Models when available and fall back to an extract of the day’s passages. Search the notes in **Today**, or search passage text from **Recordings**.

Keeper also writes a morning recap and scheduled prompts, kept in history on this iPhone. Each charging opportunity first asks iOS for the next one due, then writes the runs due after the to-dos; runs missed while no charge came are written when Keeper opens, without a notification. Recaps and prompts use Apple's on-device model only and never include Private recordings; without the model, the recap picks sentences from the transcript and a prompt says why it has no answer and offers a transcript search. iOS still chooses when a charging task runs. **Today → Recaps** shows the history and each entry with its cited passages, and **Schedules** adds, edits, turns on or off and deletes the morning recap and scheduled prompts. **Tell me when a recap is ready** (off by default) asks for notification permission when turned on; the alert says only how many entries are ready, and tapping it opens the entry. See §18 and §19 of [keeper-ai-design.md](../../docs/keeper-ai-design.md).

### Transcription language

**Archive → Speech model → Transcription language** sets the default for new automatic and manual transcriptions: **iPhone language** (the earlier behaviour, which falls back to US English when the iPhone's language has no engine), **English** or **Spanish**. A recording's screen has its own **Language** picker (**Default**, **English** or **Spanish**) that wins over the default. Keeper reads both when a recording is transcribed. Choosing a language never changes a saved transcript: tap **Transcribe** on that recording to redo it, and the recording shows the language its saved transcript was made in. Recordings already transcribed are not queued again (the transcript store keeps its format until issue #37). The choices live in `Keeper settings/transcription-language.json` under Application Support, not in the transcript store.

A chosen language never quietly becomes another one. On iOS 26, Archive shows and offers to download Apple's model for the chosen language, or says it is unavailable; Apple's AssetInventory performs the download after you tap it, and Keeper itself downloads nothing. On iOS 18–25, Archive shows whether an installed on-device recognizer for that language is available, or why not. Before exporting audio, automatic transcription checks each recording's own language. A recording whose language has no installed engine is skipped and keeps its place in the queue, and its reason shows in **Automatic transcription**; the other recordings are still transcribed. Such recordings alone don't ask iOS for charging time. A recording waiting only on an installed recognizer that is temporarily unavailable still does, but Keeper retries it at most once every 30 minutes while charging. Keeper looks again when a sync commits, the iPhone unlocks, a language choice changes, a model download ends, or Keeper returns to the foreground.

Owner checks (synthetic audio only, never a real conversation):

1. Make a Spanish text-to-speech clip on the Mac: `say -v Paulina -o es-sample.aiff "La biblioteca abre a las nueve de la mañana."` (any Spanish voice from `say -v "?"` works) then `afconvert -f WAVE -d LEI16@16000 -c 1 es-sample.aiff es-sample.wav`. In `ios/PendantTranscripts`, run `PENDANT_SPANISH_CLIP=$PWD/es-sample.wav swift test --filter SyntheticSpanishClipTests` on macOS 26 with Apple's Spanish speech model installed. Both the default and override cases should report a Spanish transcript containing "biblioteca".
2. On iOS 26, set **Transcription language** to **Spanish**. **Speech model** should name the Spanish model (not English); tap **Download speech model** and wait for "Spanish speech model installed".
3. On an iOS 18–25 device, set **Spanish** and read the speech-model line: either "On-device Spanish recognizer installed (es_…)" or the reason it is not used.
4. Play the clip from the Mac near the Pendant, sync, and open the recording. With the default set to **Spanish**, tap **Transcribe**: the recording should show "Transcribed in Spanish". Set the default back to **English**, set the recording's **Language** to **Spanish**, and transcribe again: it should show Spanish again.

## Day-one checks

1. Keep Keeper installed, leave Limitless closed, and check that **Automatic sync** is on after the first manual completion. Confirm the displayed storage percentage and the last result.
2. Leave Keeper using the Home gesture and lock the phone normally. When you next open Keeper, check **Last automatic sync**, **Last sync**, and any missing ranges. Keeper stops an active transfer when file protection changes. A later check can use an already-open archive while its protected files are accessible. If iOS prevents a write or readback, Keeper waits for unlock. After restarting the phone, unlock it once.
3. When the Pendant has been out of range and returns, check that new audio eventually appears in **Recordings**. If the app was force-quit from the app switcher, open it again. Bluetooth must be on, and Keeper needs Bluetooth permission. Check **Settings → General → Background App Refresh**. Low Power Mode can disable refresh and delay the next check.
4. If Keeper shows a recovery warning, keep the original recorder nearby and follow the recovery steps below. On a full iPhone, free space and tap **Retry after freeing space**. Check **Archive** and play a new recording before relying on unattended capture.
5. After syncing a spoken recording, check **Archive → Automatic transcription**, connect the iPhone to power, and leave Keeper using the Home gesture. At a later check, look for a new **Last run** time and a smaller queue. If an engine is unavailable, follow the speech-model or permission steps under **First iPhone check** and check again after a charging opportunity.
6. In **Today**, open the recording’s day, read the summary, tap a recognizable passage, and press **Play**. Verify that playback starts at the words you selected. Open **Recordings → Search** and check the same passage there.

7. Conversation cards on Today: after a charging run that transcribed a spoken day, open that day in **Today** and check that its conversation cards show above the daily note, and that tapping a card plays from its first passage. Check that daily notes, passage playback and search still work as in step 6.

8. Reminders: after an overnight charge that transcribed a spoken day (synthetic speech only), open **Reminders** and check that suggested to-dos appear under **Suggested** with the tab's badge counting them. Tap **Accept** on one and check that it moves into a day group (or **No date**) and the badge drops by one; **Dismiss** another and check that it disappears and doesn't come back after the next charge.
9. Tap a suggested or accepted to-do and press the play button under **Heard in**: the recording opens at the words it was heard in, also for a recording whose audio was moved to iCloud. Mark that recording **Private** in Recordings, return to the to-do and check that it shows only the time it was heard, with no words; an undecided suggestion from it disappears.
10. Tap **New**, add a to-do with a due date and time, and check that it lands in the right day group. Open it, change its words, list and due date, then clear the due date; tick its checkbox and check that it moves to **Done**, then untick it there and check that it comes back. In **Lists**, create, rename and delete a list and check that its to-dos move to Keeper's own list.
11. With one day marked Private and suggestions from another day waiting, force-quit Keeper, lock and unlock the iPhone, and open **Reminders**: the other day's suggestions show and the badge counts them (they aren't hidden as Private). Filter to one list, open a suggestion, clear its words and tap **Dismiss**: it is turned down without asking for words. Open another, change its list in the details and tap **Save**: the sheet closes only after the change is saved, never while the list filter no longer shows it.

## If sync stops midway

Relaunch Keeper with the original Pendant nearby and the iPhone unlocked. Keeper reads its journal and attempts to stop a possibly active batch on a fresh connection. If the warning persists, tap **Stop interrupted sync**. **Check on a fresh connection** requests the recorder’s status. If asked to identify the original recorder, select it only if you recognize it. Once Keeper confirms downloads are off, tap **Sync now** again. It verifies pages already saved and shows any ranges still outstanding. After a storage error, free space and use **Retry after freeing space**.

## If the Pendant was left downloading

Another app, such as Limitless, or an earlier session can leave the Pendant in a download mode with no Keeper sync in the journal. If the preflight status reply matches Keeper's request, is otherwise valid, reports consistent storage values (the same check the ordinary preflight applies), and reports a known download mode (1 BLE batch, 2 BLE realtime or 3 Wi-Fi), Keeper does the following:

1. It records `foundDownloadsOn` in the journal.
2. It sends one stop, the same command it uses for cleanup.
3. It asks for status again.

Keeper continues only when a matching reply confirms downloads are off; it then records `downloadsOnStopConfirmed`. The ordinary sync follows, with its own journal entry before the batch. If the Pendant doesn't confirm, the attempt ends and records `downloadsOnStopUnconfirmed`, and automatic sync backs off as for any other failure. An unknown mode, or a reply that is otherwise invalid, is refused as before and gets no stop.

Each sync attempt sends at most one recovery stop. That limit is separate from the normal stop that ends a batch Keeper journaled, which it never counts. A recovered attempt that goes on to sync therefore sends two stops: the recovery stop before any batch, then its own batch's stop.

Pages that arrive during recovery are never saved, acknowledged or freed; the following batch delivers them again. Recovery lasts until Keeper journals the batch, including the wait for the archive to be ready after downloads are confirmed off. Keeper then discards any partly received message, so later fragments cannot complete it. Nothing that arrives is saved until the Pendant has acknowledged the batch's START, and Keeper records that acknowledgement in the sync journal first. Pages can arrive before that acknowledgement. Keeper holds them in memory and saves them in order once the acknowledgement is recorded. Each one is checked as it arrives, as on `main`: a page that conflicts with the archived copy, does not verify or does not belong to the batch locks storage freeing at once. It holds at most 1024 Bluetooth notifications or 512 KiB before the acknowledgement, counting fragments of unfinished pages too. These are memory limits; how often a real sync would reach them has not been measured. Past that, the batch stops, nothing from it is kept, and the pages stay on the Pendant for the next sync. If the START fails or the batch stops first, the held pages are discarded. A batch whose START is never acknowledged locks storage freeing until the trial is run again, even if nothing was held, because pages may have arrived and been discarded unread. The sync journal marks every batch as unverified from before its START until Keeper has checked everything that arrived early and the archive has saved it. If saving fails, the connection drops first or a page arrives damaged, the batch stays unverified and storage freeing locks. If Keeper closes or crashes while a batch is still unverified, the next launch locks storage freeing before it touches that batch, even before the archive opens or while the iPhone is locked. A START write that fails before anything is sent does not lock. If a finished sync cannot be closed in the journal, syncing waits with a Retry button until it can. If the storage-freeing lock is saved but cannot be applied yet, for example because something other than the permit file sits in its place, syncing continues and storage freeing stays locked; Keeper renames such an entry aside and never deletes it. If the iPhone is full at launch, Keeper still stops an interrupted batch. While such a lock waits, a pending check of an earlier storage-free request waits too, and Sync now copies recordings as usual. A damaged fragment locks it too. Any partly received message that does not complete normally, whether dropped at a batch's START or STOP, at the limit above, when the attempt ends or the link closes, or still open when Keeper is about to free storage or pass the storage trial, locks storage freeing until the trial is run again. Keeper does not look inside it. After recovering from downloads left on, a qualified Pendant therefore usually needs the storage trial again. Storage freeing is off by default: it runs only after the owner explicitly confirms the supervised storage-free trial, and nothing in this build prohibits it. If background time runs out, or the START write fails, the batch is stopped and nothing that arrives during that stop, or on a later connection made to stop it, is kept. That stop only cleans up: it frees no Pendant storage. Nothing that arrives before a batch, such as during the status check, is saved either. A malformed fragment during recovery ends the attempt and its bytes are never written to the archive. Diagnostics list only its header values (index, sequence and count) and, for every other field, the field number, wire type and length.

**Downgrade risk.** Builds before this change cannot read a journal that contains `foundDownloadsOn`, `downloadsOnStopConfirmed` or `downloadsOnStopUnconfirmed`. Such a build keeps a copy as `sync-journal-unreadable-<UUID>.json`, starts a new journal with only a possibly active batch to stop, and loses the sync history and outstanding ranges from view. Reinstalling the newer build does not bring them back automatically. After a recovery event is written, do not install an older build.

**Pendant storage used** is updated from every status reply that matches Keeper's request, including refused ones, and shows when it was read.

## Diagnostics

When Keeper refuses a status reply, the Sync message ends with the reason in parentheses, for example “(Pendant reported downloads on, mode 1.)”. **Archive → Diagnostics** lists the last 20 refused replies and the storage-freeing notices kept off screen.

Both are saved in `Library/Application Support/Pendant Keeper/Diagnostics/status-diagnostics.json` in Keeper’s data container, in a folder beside `sync-journal.json`. Builds before this change kept it beside the journal. Keeper reads that file only while the new one is missing or damaged, and the first write copies its entries to the new folder. It never deletes the old file. If `Diagnostics` is not a plain folder, for example a symbolic link, or the file cannot be read, Keeper says so in **Archive → Diagnostics** as soon as it starts, and reads and writes nothing there until that is fixed. The file is excluded from backup and readable after first unlock. It is written in the background, never on the main thread, and entries recorded in quick succession share one write, so recording a refused reply never delays the radio. Its temporary files stay inside the Diagnostics folder. A file with more than 20 entries of a kind is trimmed to the newest 20 when read. Keeper never holds background time for diagnostics: if iOS suspends Keeper while a write is queued, the newest entries can be lost, and the file keeps its earlier contents. Copy it from a connected iPhone with:

```sh
xcrun devicectl device copy from --device <device-id> --domain-type appDataContainer \
  --domain-identifier com.tinatsntx.pendantkeeper.sideload \
  --source "Library/Application Support/Pendant Keeper/Diagnostics/status-diagnostics.json" --destination status-diagnostics.json
```

The JSON has `statusRejections` (at most 20, oldest first) and `storageFreeing` (at most 20; a repeated notice updates `last` and `repeats`). Each status rejection has:

- `date`, `phase` (`preflight`, `stopConfirmation`, `cleanupStop` or `freshStatus`) and `requestID`, the ID Keeper sent.
- `code` and `diagnosis`: the first check that failed, such as `unexpectedTopLevelField`, `noResponseMessage`, `requestIDMismatch`, `extraResponseField`, `downloadsOn` (modes 1–3 only), `unknownMode` (any other non-OFF mode, described as “Pendant reported an unknown mode N.”), `deviceStatusFieldRejected`, `malformedField`, `modeOmitted`, `storageMissing` or `storageInvalid`. A malformed fragment during recovery is `recoveryInvalidFragment`, and its `payload` keeps only the fragment header values; a reply the check never examined starts with `unexamined:`.
- `payload`: `byteCount`, `complete`, `truncated`, `unparsed`, and `fields`. Each field has a dotted `path` (`5.6` is status field 6), `wireType`, a `value` for varints and a `length` otherwise. Top-level fields, the members of status (5) and response (6), and the members of status's nested messages (including storage, `5.5`) are listed. No payload bytes are recorded.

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
