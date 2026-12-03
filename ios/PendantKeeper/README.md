# Pendant Keeper

Pendant Keeper copies recordings from an already-paired Limitless Pendant to the iPhone. It saves the original page bytes, verifies their hashes and tracks gaps in the page range the Pendant reported. A matching replay counts as already archived. Differing or unverified bytes are kept for review. Keeper copies the pages with status, batch start and batch stop. Automatic storage freeing stays locked until the owner completes the supervised trial in Archive.

- **Today** lists daily notes. Open a day for its summary and passages. Tap a passage to open its recording at the matching playback offset.
- **Recordings** groups playable audio by day. Open a recording to play, seek, change speed, share audio or transcribe. Search a transcript to jump to a passage.
- **Sync** shows automatic sync settings, transfer progress, the last result and outstanding page ranges.
- **Archive** shows saved pages, evidence needing review, the transcription queue, speech model status on iOS 26, and the export to Files. **Diagnostics** shows recent journal events and the synthetic storage test.

Local raw pages, the ledger and the offload index in Application Support are eligible for iCloud device backup. Derived audio, transcripts, exports and the storage-freeing journal are excluded. Recognition runs on the iPhone. On iOS 26, tapping **Download speech model** asks Apple’s system service to install the language model. Viewing model status does not start the download.

## Install from Xcode

1. On the Mac, open `ios/PendantKeeper/PendantKeeper.xcodeproj` from the Keeper checkout in Xcode 26. The iPhone must run iOS 18 or later.
2. In **Xcode → Settings → Accounts**, sign in with your Apple Account. Select the **PendantKeeper** app target, open **Signing & Capabilities**, enable **Automatically manage signing** and select your team. A free **Personal Team** works for development installs and its profile expires after seven days.
3. Use `com.tinatsntx.pendantkeeper` as the bundle identifier. If Xcode says it is unavailable, choose a unique identifier under your team. Set the same team and identifier across configurations and keep them for future updates so the iPhone opens the same archive.
4. Connect and unlock the iPhone, select the **PendantKeeper** scheme and the iPhone as the run destination, then choose **Product → Run**. Follow Xcode’s trust or Developer Mode prompts if shown. **PendantKeeper-Provisioning** builds the same app with the Provisioning configuration.

## First iPhone check

1. **Sync.** Close Limitless and keep the already-paired Pendant near the unlocked iPhone. Open Keeper, go to **Sync → Sync now**, allow Bluetooth access if prompted, and select your Pendant. Keep Keeper in the foreground.
2. **Check coverage.** Watch the received page count, rate and estimated time. In **Last sync**, look for **Complete** or **Partial — sync again to continue**. For a partial result, check **Still to download**, **Outstanding pages from saved windows**, and the counts kept for review. In **Archive**, outstanding evidence appears under **Needs review**.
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

An automatic check that never reaches the Pendant is not a failure. That covers a search or connection timeout, iOS reporting that the connection request timed out, or background time that ends, before any connection is made. **Sync** shows **Pendant not in range** with the time of that check. Keeper keeps its reconnect request with iOS and waits the normal interval before its next timed check. It does not add a retry delay or send a failure alert. When the Pendant comes back into range, iOS completes the reconnect request and wakes Keeper, which starts a sync from that wake. iOS decides when that happens and how much background time Keeper gets. Keeper reads its remaining background time once for each wake. If less than about 16 seconds are left, which leaves under five seconds to search after the time reserved for a safe stop, it does not search and records nothing, so the next timed check is not pushed back. It keeps that wake in memory and honors it the next time it runs with enough time, such as when you open it or at a background refresh. A wake is used up only when a search starts, or when Bluetooth is off or not allowed, which is a failure. A background refresh that ends early drops only its own wake, not one that is still waiting, such as for the archive to open. If iOS ends Keeper before then, the wake is lost, and the next launch starts its own check. Out-of-range checks never delay the return sync or the check that starts when Keeper opens. A retry delay from a real failure still applies to both. These still count as failures: Bluetooth off or not allowed for Keeper, any other connection error such as a pairing or encryption error, and a Pendant that connects but never becomes ready, errors, stalls, fails verification or leaves the downloads-off gate unresolved.

## Freeing Pendant storage

In **Archive → Pendant storage**, check that iCloud Backup is on for this iPhone, that Keeper is included, and that the device backup has completed. Keeper verifies file eligibility. iOS manages backup completion.

Complete a sync and allow 24 hours for the verified copies to age. **First storage-free trial** asks for confirmation before permanently freeing up to 32 eligible pages. Keep Keeper open for the trial. It retains the newest 64 pages, reads fresh recorder status, and downloads the remaining window to verify the result. With the default preference, passing the trial turns on **Automatic storage freeing**. It can free up to 128 eligible pages after a complete sync. Turn the toggle off to stop future automatic submissions.

A pending request is checked against the original recorder after any interrupted batch has stopped. Keeper does not resend that request. If Keeper reports an anomaly, read its notice in Archive before considering another supervised trial.

When the Pendant starts a new recording session, the oldest pages it still holds belong to the earlier session. Keeper verifies each page against the archived copy for its own session, so trials and automatic freeing continue across a session change. The pages in one window must run from older to newer sessions, and no page may come from a session newer than the one the Pendant reports.

Turning **Automatic storage freeing** back on checks that every page that could enter a storage-free request has its verified copy on this iPhone. Pages already in iCloud Drive with a valid receipt are skipped when they cannot enter one: Keeper confirmed freeing them, or they came from a different Pendant, for example one you forgot.

Storage-freeing records never stop a sync. If Keeper can't save them, recordings still copy to the iPhone. Freeing stays locked until another supervised trial, and that Pendant's recordings stay on the iPhone until a later save succeeds.

## Recording storage on the iPhone

Archive shows original audio on this iPhone and in iCloud Drive. Keeper trims the least recently used derived audio when its cache exceeds 1 GB or free space falls below 2 GB. The two Personal Team schemes keep raw recordings on the phone.

The **PendantKeeper-iCloud** scheme requires an Apple Developer Program team, an associated iCloud Documents container, and iCloud Drive enabled on the phone. Its default offload age is 30 days. Set an age from 7 to 365 days in Archive. Keeper re-hashes the Drive page and manifest, checks that iOS has uploaded both, and syncs a local receipt before removing the phone copy. Downloading a recording verifies its hash again. The Drive document then holds its original audio.

Pages leave the iPhone only after Keeper has freed them from the Pendant, or after you forget an old Pendant. With automatic storage freeing on, Keeper frees the oldest pages first after each complete sync, so in normal use every page eventually qualifies. A page Keeper has not freed stays on the iPhone however old it is: the Pendant may still hold it, and the next sync would bring it back. Archive says how many old pages are waiting and why.

To let the recordings of a Pendant you no longer use move to iCloud Drive, choose **Forget a Pendant…** in Archive. You can't forget the Pendant you sync with, a Pendant with an unfinished sync, or one whose storage-free request is still being checked. Keeper keeps this choice in the part of the archive that device backups include, so a restored iPhone still has it. After a restore, iOS gives your Pendant a new identity, so its old identity appears in that list. If a forgotten Pendant syncs again, Keeper starts tracking it again before it saves that Pendant's first page. Its recordings then stay on the iPhone until Keeper frees them from it, and Archive says so. **Remember** undoes a forget.

Keeper also keeps a Pendant's recordings on the iPhone in these cases, and Archive shows the reason:

- A storage-free request is waiting to be checked. This pauses offload for every Pendant until the check finishes.
- A storage-free request for that Pendant was not confirmed. This lasts until Keeper next checks that Pendant's storage.
- The Pendant sent pages again that Keeper had confirmed freeing. This lasts until a sync shows those pages are gone, or the Pendant reports that it is empty.
- Keeper could not save its storage-freeing records. This lasts until a later save succeeds.

Apart from the first case, each one affects only its own Pendant, and forgetting a Pendant ends them. A page repaired from an older Keeper's empty copy follows the same rules. Keeper keeps the empty copy as review evidence, so the repaired page stays on the iPhone, and Archive says why.

The regular export lists Drive originals by path and hash. **Complete export with iCloud audio** downloads and verifies the originals before publishing the export. Recording storage maintenance runs after sync and during a power-and-network background opportunity. Automatic freeing stays locked after an unconfirmed deletion or a redelivery until another supervised trial passes.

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

The simulator exercises sync, interruption, storage faults and export with synthetic data. An unsigned generic iOS build checks device compilation and networking linkage. A signed install with your team, actual Pendant transfer and recovery, real audio playback, speech model installation and recognition, charging-task delivery and expiration, daily notes and passage alignment by ear, locked or background operation, and the phone-to-PC export round trip still need an owner-run check.
