# Pendant Keeper: building and maintaining the app

For everyday use, read the [guide](../../docs/guide.md). For what can leave the phone, see [the table in the main README](../../README.md#what-leaves-your-iphone). This page covers building, installing, checking and diagnosing the app, and how it recovers from faults. How the AI features are built is in [keeper-ai-design.md](../../docs/keeper-ai-design.md).

## Install and update

Every build of Pendant Keeper, from the Mac or from GitHub Actions, is the same app: bundle ID `com.tinatsntx.pendantkeeper.sideload`, named Pendant Keeper. The project sets both, and the IPA workflow checks them and fails if a build has anything else. Only after that check does it rename test builds to **PK TEST**. Never change the bundle ID: the recordings on the phone belong to the app with that ID.

On the owner's phone, install and update only through Signulous:

1. In GitHub Actions, run the **Keeper IPA** workflow on main, then open that successful run and download the **Pendant-Keeper-unsigned-ipa** artifact. Its file is named `Pendant-Keeper-<version>-<run>-<commit>-unsigned.ipa`.
   Install only from runs on main titled **Install: Pendant Keeper build …**, never a file starting with `TEST-` (test builds from manual runs on other branches, which show as **PK TEST** on the home screen).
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
2. **Check coverage.** Watch the received page count, rate and estimated time. In **Last sync**, look for **Complete** or **Incomplete — tap Sync now to finish**. For an incomplete result, check **Remaining** and the counts kept for review. In **Archive**, outstanding evidence appears under **Review skipped files**.

   The Pendant's status can name, as its newest page, the page it is still writing. When the free-page count shows that page is not yet stored, Keeper expects only the stored pages, ending one index before it. A later sync collects that page after the Pendant seals it, and a page sealed during the batch is archived without blocking completion. When the counts match the full reported range, Keeper expects every reported page. When they match neither reading, or the bounds are reversed while slots are occupied, Keeper reports that the status doesn't agree and the sync stays incomplete; it never counts as complete or empty.

   Pages that open or close a recording carry a recording-boundary record with no audio packet. Keeper archives them as ordinary playable pages. A page that names a single index but fails verification is kept byte for byte for review and counts as activity, so the stall message appears only when the Pendant really stops sending. When every expected page has arrived but some could not be verified, Keeper stops at once and reports how many.
3. **Play.** Open **Recordings**, choose a recording with a recognizable spoken passage, and tap **Play**. Check that the displayed day and the sound match the recording.
4. **Transcribe and search.** On iOS 26, open **Archive → Speech model**. If offered, tap **Download speech model** once and keep the view open until it reports installation. An already-installed model is ready. Return to the recording, tap **Transcribe** and wait for the transcript. If the analyzer is unavailable, use the on-device recognition button when offered and allow speech recognition if prompted. Tap a segment and press **Play**. Then use **Recordings → Search**, enter a word you heard, tap the result and press **Play**. Both jumps should begin at the selected passage.
5. **Export to the PC.** Open **Archive → Save backup to Files** and wait for the destination folder to appear. An archive containing only evidence offers **Export skipped files**. In **Files → On My iPhone → Pendant Keeper → Exports**, copy the entire dated folder to external storage for the PC. Alternatively, connect the iPhone to the Mac, open **Finder → iPhone → Files → Pendant Keeper**, copy **Exports**, and transfer the dated folder to the PC.
6. From the repository on the PC, run the verifier against the dated folder that contains `export-manifest.json`. Replace the example paths below. Keep the report directory outside the copy.

   ```powershell
   python archive_verify.py scan "D:\Keeper\copied-export" --out "D:\Keeper\verification-report"
   python archive_verify.py check-copy "D:\Keeper\copied-export\export-manifest.json" "D:\Keeper\copied-export"
   ```

   Look for **PASS**. Keep the export and report together for reference. The archive export includes raw pages, ledger, journal, manifests and any review evidence. Use the recording’s share controls for playable audio.

   Interrupted writes are copied byte for byte under `recovery/pending/` and checked against the export manifest. If an older Keeper recorded a receipt without a corresponding evidence file, `recovery/unconfirmed-evidence-receipts.json` lists it. The verifier reports Finder’s `.DS_Store` and `._*` files as ignored during scan and copy checks.

## Automatic sync

Complete **Sync now** once with the paired Pendant. Keeper then turns **Automatic sync** on and asks for local notification permission. An upgrade recognizes a completed sync in the existing journal and preserves an explicit Off setting. **Sync now** remains available at any time the engine is idle.

Keeper remembers the selected recorder and asks iOS to reconnect when it comes back into range. Launching Keeper, returning to the foreground, unlocking after a storage pause, and an iOS background refresh can also start a check. While iOS gives it execution time, the iPhone app aims to check every five minutes. It also requests a background refresh with a five-minute minimum delay. **Next check** shows the expected time or what Keeper is waiting for. iOS may wake Keeper later.

**Last sync** shows the most recent transfer and, for new entries, whether it started automatically or manually. **Last auto-sync** updates on a successful automatic sync. A manual sync or a check that skips an unchanged range leaves that time alone. If the Pendant sends extra pages while recording, Keeper counts the automatic sync when the original range is verified and the final status confirms those extra pages are stored. Keeper still checks for newer recordings on the next wake.

**After current sync** means a manual sync is running. **Recovering interrupted sync** means Keeper is checking that the previous download stopped. If **After recovery** remains while Keeper is idle, bring the Pendant nearby and follow the recovery prompt in **Pendant**.

Each automatic check asks for fresh status. Keeper skips a transfer when the recorder, session, page bounds, free and total counts match a verified sync from the last ten minutes. In the same app session it can also skip for up to an hour when the last download covered every sealed page in the final status and the local archive is unchanged. This extra check never frees storage or extends the verification time. A newly sealed page triggers a download even if the bounds stay the same. **Sync now** still requests a full check.

The Pendant's [batch command](https://github.com/MAkcanca/pendant-cli/blob/5e0eace94042096a74944861cc4d60060cd3aa8f/proto/server.proto#L105-L108) has no starting page. When new recordings arrive the Pendant can resend older pages first. Keeper verifies matching pages and counts them as **already saved**. If the connection drops partway, the pages already saved stay on the iPhone, but the next download starts again from the oldest page the Pendant still holds. Freeing space on the Pendant is what makes it shorter. Storage alerts still apply at 75% and 90%.

Keeper allows one transfer at a time. It writes the journal before starting a batch, stops on a stall or expiration, and requires the original recorder’s matching downloads-off reply. After an interruption it attempts cleanup on a fresh link. An unresolved gate or a full iPhone archive needs attention in **Sync**. Automatic failures retry after 5, 10, 20, 40, 80, then 120 minutes, with a local alert after the fourth consecutive failure. **Daily audio summary** is optional and defaults to off. It schedules a local 9 p.m. notification with the number of minutes newly archived that day.

An automatic check that never reaches the Pendant is not a failure. That covers a search or connection timeout, iOS reporting that the connection request timed out, or background time that ends, before any connection is made. **Sync** shows **Pendant not in range** with the time of that check. Keeper keeps its reconnect request with iOS and waits the normal interval before its next timed check. It does not add a retry delay or send a failure alert. When the Pendant comes back into range, iOS completes the reconnect request and wakes Keeper, which starts a sync from that wake. iOS decides when that happens and how much background time Keeper gets.

While a storage-free request is waiting to be checked against its recorder, that check comes before any sync. A wake starts it at most once every five minutes. Like a sync, an automatic check also waits for a retry delay from a real failure, and Keeper times its next check for the later of the two. **Sync now** checks at once. Both searches need the same minimum window. Keeper reads its remaining background time once for each wake. If less than about 16 seconds are left, there are under five seconds to search after the time reserved for a safe stop. Keeper then starts neither search and records nothing. The next timed check and the five-minute storage check are not pushed back. It keeps that wake in memory and honors it the next time it runs with enough time, such as when the Pendant returns, when you open Keeper or at a background refresh. A wake is used up only when a search starts, or when Bluetooth is off or not allowed, which is a failure. A background refresh that ends early drops only its own wake, not one that is still waiting, such as for the archive to open. If iOS ends Keeper before then, the wake is lost, and the next launch starts its own check.

Out-of-range checks never delay the return sync or the check that starts when Keeper opens. A retry delay from a real failure still applies to both. These still count as failures: Bluetooth off or not allowed for Keeper, any other connection error such as a pairing or encryption error, and a Pendant that connects but never becomes ready, errors, stalls, fails verification or leaves the downloads-off gate unresolved.

Pairing and encryption errors (`CBError` 14, 15 and 16, `CBATTError` 5, 12 and 15) also get their own steps at the top of **Sync**, a line on Today and a line in the diagnostic report. None has been seen from a real Pendant yet. This is only information: Keeper connects, retries and frees storage as for any other connection error. The steps go away once that Pendant answers with a status Keeper accepts, and aren't kept when Keeper closes. A problem with the journal or archive comes first: the steps show once it is resolved. If the problem is with a Pendant that isn't the selected one, the steps say so and don't suggest forgetting a Bluetooth device.

## Transcript store

Saving a transcript survives a full disk or the app being killed partway ([issue #37](https://github.com/tinatsntx/pendant/issues/37), shipped in [#43](https://github.com/tinatsntx/pendant/pull/43)). Keeper rebuilds the search index beside the current one and swaps it in with one rename. Words for recordings whose saved transcript is missing or unreadable are carried over. While a rebuild can't finish, reads and saves keep using the current index. A rebuild needs room for a second index, so keep some space free on the iPhone.

The `transcripts-macos.yml` workflow runs the store against a full disk and a kill at every write step. It is manual (`workflow_dispatch`) only. Coding agents request Xcode and Simulator tests with `/test-ios` on the pull request; see `AGENTS.md`.

## Speaker names

Names given by hand are in `Saved Speakers/speakers.json`. That file can't be opened while the iPhone is locked and is left out of its backup. It has four parts, and none holds a passage's words:

- `people`: each name.
- `labels`: a SHA-256 of a passage's recording ID, start, end and words, and who said it.
- `spans`: the recording ID, start and end each label was given for, oldest first. An entry whose passage isn't in `labels` marks a name that was removed or forgotten, so an older name can't come back.
- `placed`: whether older labels have been looked up (see below).

`SpeakerBook.person(at:)` finds the name for both the recording screen and a Today conversation. A name needs more than half of the passage's time in the same recording, and a newer label or removal beats an older one where they overlap. The exact passage a name was given for counts as covered by it, even if its time isn't known. Nothing runs when a transcript is replaced, so it makes no difference if the iPhone was locked.

Times are safe to compare because a recording's ID names its first page and packet, and a recording has no gaps. New pages at the end keep the ID and every offset. An earlier page gives the recording a new ID, and names do not follow it there. A change in how Keeper reads pages (`FlashPage.interpretationRevision`) could move offsets inside a recording, so each span records that number, and spans with another number are not matched.

**Before raising that number,** decide how to treat names on transcripts from the old reading. A saved transcript doesn't record the number. If the new reading changes a recording's length, automatic transcription queues it again, but until then a name given on the old transcript would be saved with the new number and the old times. Recordings that automatic transcription skips could stay that way. A test fails when the number changes, as a reminder. The current number is older than speaker names.

Labels from builds before `spans` get their times once from the saved transcripts, before Keeper transcribes anything. Then `placed` is set. If the lookup is stopped by a lock or a time limit, or a file can't be read or saved, Keeper looks again before the next transcription. While the iPhone is locked it transcribes without the lookup, because the names can't be read. A label whose transcript has already been replaced has no time to find: it still names only its exact passage, and its name doesn't come back on the new one.

A damaged time costs only itself: the exact passage keeps its name, or stays without one, and Keeper looks the time up again.

An older build still reads the file and uses `people` and `labels`. When it saves a change it drops `spans`. After you update again, Keeper finds the times again for passages in the current transcripts; names on passages that were already replaced are not shown.

## Freeing Pendant storage

**Pendant → Sync** shows the download and the storage check separately. The bar counts each required page once. “Already saved” means Keeper recognized a page sent again. The time estimate uses the observed transfer rate after at least 32 pages and three seconds. Checking saved copies, freeing space and transcribing speech can continue after that estimate reaches zero.

**Last confirmed progress** shows the last advance the Pendant reported, even when a later request went unanswered. **Last confirmed Auto-free** shows a completed check. Each count includes the date and time of the report. New recordings can increase the pages on the Pendant afterward. A finished download alone cannot confirm that any space was freed.

**Auto-free Pendant space** is an optional setting in Sync. When it is on and a download finishes with the phone locked, Keeper saves a reminder to check that sync again. It does the same if you unlock before the download finishes. Leave your Pendant nearby. When iOS gives Keeper time to run with the archive unlocked, it reconnects to the same Pendant and checks that downloads are off. It can do this without downloading the batch again. Switching Auto-free off cancels the waiting check.

Keeper works from the oldest stored page forward. It reads each local recording page again and checks its identity and checksum before asking the Pendant to free that group. Gaps, conflicting records, unreadable files or an offload receipt without the local file stop cleanup. The unlock check keeps at least the newest 64 pages from the finished download and all later pages. A changed recorder or recording session, an interrupted download or an unconfirmed write can leave pages for the next sync. The Pendant can still replay those pages.

**Full Pendant with repeated downloads.** With Auto-free on and more than 64 stored pages, Keeper skips the optional clock update when checking a full Pendant. It also postpones the clock for the first check of interrupted saves, since unexpected traffic can prevent Keeper from verifying that download. A complete download from an older version may need one fresh verification. Keep the app open and the iPhone unlocked for that sync.

After a verified full download, the recording session can advance while the stored pages stay the same. If the storage check is waiting for unlock, automatic checks of that same full range can read status without replacing the completed download. Unlock the iPhone with the Pendant nearby. The storage check still needs the exact session confirmed at the end of the download. If the live session has changed, Keeper leaves the pages in place.

If the first page contains only a recognized device report, Keeper can verify it by matching the complete incoming page to the saved copy and checking the local file again before freeing space. If both the download and the storage check identify encrypted audio or an unsupported first page, the same build keeps checking status without automatically downloading that unchanged full range again. A generic warning from an older version cannot cause this pause.

For other temporary problems, Keeper normally retries after one hour, then two and then four. Conflicting copies of the oldest page or an unresolved interrupted-file comparison can extend this to 24 hours from the download. Status checks never extend these waits or authorize clearing pages. Changed storage, a different Pendant or a session that went backwards requires fresh verification. **Sync now** remains available.

**Check oldest saved page** in **Pendant → Archive** inspects the saved index and, when needed, one verified local file from the last complete download. It is available when Auto-free is on and no result is available for that download. The check cannot create a retry delay or authorize a storage write. **Auto-free paused** reports an actual refusal and when it happened. While the iPhone is unlocked, Diagnostics can identify the oldest page's format without including its audio or log text.

**Today** shows **Pendant full at last check** separately from the latest visible conversation. A recent Bluetooth check or an older transcript finishing today cannot establish that the Pendant saved new audio. Tap **View sync and storage** to see the latest result. After space is confirmed, look for new pages in the next download and a recording with the new date.

After Auto-free verifies the interrupted files and confirms that space was freed, normal clock updates resume on the next non-full sync, even if the Pendant recorded more pages in the meantime. For unresolved files, Keeper alternates verification and clock updates on non-full downloads. Unexpected traffic during a clock update still blocks freeing on that transfer. Keeper skips the clock for the next verification.

The separate supervised storage-free trial has its own requirements. The Archive screen shows its button only once a trial has passed or is waiting for confirmation. A new install offers **Free space on Pendant** and **Auto-free Pendant space** instead.

In **Archive → Pendant storage**, check that iCloud Backup is on for this iPhone, that Keeper is included, and that the device backup has completed. Keeper verifies file eligibility. iOS manages backup completion.

Complete a sync and allow 24 hours for the verified copies to age. The first storage-free trial asks for confirmation before permanently freeing up to 32 eligible pages. Keep Keeper open for the trial. It retains the newest 64 pages, reads fresh recorder status, and downloads the remaining window to verify the result. With the default preference, passing the trial turns on **Automatic storage freeing**. It can free up to 128 eligible pages after a complete sync. Turn the toggle off to stop future automatic submissions.

A pending request is checked against the original recorder after any interrupted batch has stopped. Keeper does not resend that request. If Keeper reports an anomaly, read its notice in Archive before considering another supervised trial.

Until storage freeing is in use, a storage-freeing lock or rejected page does not raise an alert. Storage freeing is in use once a supervised trial has passed or was started in this session, a storage-free request awaits its status check, or any recorder has confirmed an earlier request. The last condition is app-wide: a confirmed request from any recorder counts, not only the selected one. The **Automatic storage freeing** preference alone does not count: it is on by default and frees nothing before a trial passes. The notice still appears in **Archive → Pendant storage** and is listed in **Archive → Diagnostics**.

## Recording storage on the iPhone

Local raw pages, the ledger, the offload index and `Assistant Library` (AI settings, Ask chats and stars, to-dos and their lists) in Application Support are eligible for iCloud device backup. Derived audio, transcripts, exports, the storage-freeing journal and `Limitless History` (imported Limitless history, which can be imported again from the export folder) are excluded. Recognition runs on the iPhone. On iOS 26, tapping **Download speech model** asks Apple’s system service to install the language model. Viewing model status does not start the download.

Archive shows original audio on this iPhone and in iCloud Drive. Keeper trims the least recently used derived audio when its cache exceeds 1 GB or free space falls below 2 GB. The two Personal Team schemes keep raw recordings on the phone.

The **PendantKeeper-iCloud** scheme requires an Apple Developer Program team, an iCloud Documents container associated with the app’s bundle ID, and iCloud Drive enabled on the phone. Its default offload age is 30 days. Set an age from 7 to 365 days in Archive. Keeper re-hashes the Drive page and manifest, checks that iOS has uploaded both, and syncs a local receipt before removing the phone copy. Downloading a recording verifies its hash again. The Drive document then holds its original audio.

The regular export lists Drive originals by path and hash. **Complete export with iCloud audio** downloads and verifies the originals before publishing the export. Recording storage maintenance runs after sync and during a power-and-network background opportunity. A pending or unconfirmed Pendant deletion holds raw-page offload.

## Automatic transcription

**Today → Search transcripts** opens the saved words even while the recording list is indexing. The search for daily notes and history can also send the same phrase to transcript search. Today groups conversations by recording date. **All dates** opens older days.

Open a conversation to read it. Keeper can show the selected clip as a read-only **Saved excerpt** while it checks the full conversation. Private marks, missing date evidence or a changed recording can prevent the preview. Playback and sharing wait for the full check. **Find in transcript** searches all the passages in the conversation locally, including text farther down the list. Tap a time to hear the original audio or clear the search to return to the full transcript.

On large archives, Keeper checks pages in batches before it starts recognizing speech. Today shows the number checked. A foreground speech pass gets time for recognition after indexing. Background work still depends on the time iOS gives Keeper.

**Pendant → Transcription** shows how many listed audio clips have saved transcripts for the last complete download and for the library. A clip can include many pages. Some pages contain only device data. A clip counts as saved when its indexed transcript matches the current recording. The queue lists clips waiting for speech and counts those in iCloud, below the duration setting or at the retry limit separately. A replay of the same audio keeps the existing transcript. Diagnostics include counts and times without the words.

**Pending archive files.** An interrupted write may be the only copy of a recording. Keep the files. Manual freeing cannot verify them. With Auto-free already on, use **Pendant → Sync and verify for Auto-free** with the phone unlocked. **Check saved copies** compares files on the iPhone. A match can remain listed because Keeper preserves the interrupted files. Auto-free checks them again against the local archive and requires a verified download and fresh storage status from the same Pendant. Different or unverified copies block freeing. A successful check keeps the newest 64 pages or more. **Last confirmed Auto-free** shows when the Pendant confirmed how many pages were freed and how many remained. It survives an app restart and applies only to the selected Pendant. A new release always requires a new check.

Archive lists **Interrupted saves** separately. **Review skipped files** counts unverified packets, conflicts and quarantined files only. Clearing skipped files does not fix interrupted writes.

Keeper transcribes the newest local audio first, including short replies unless you set a cutoff. Each automatic recent pass can also take up to 24 older clips. When a sync starts, the clip already in progress can finish. Keeper checks for new work when the archive is ready again, even while you use another app if iOS gives Keeper time. **Saved in background** shows the most recent background save by this worker since launch. **Resume transcription** is available when the queue is paused.

For a large queue on iOS 26 or later, tap **Today → Start a longer run (optional)** once and switch apps. Wait for the run to start before switching. This asks iOS for a longer session with progress and a stop control. Each pass checks for new audio first and can include up to 200 older clips. The run can pause when the phone locks or iOS needs the resources. Automatic retries continue. After two interruptions on the same clip, Keeper leaves it for a longer charging run. A changed recording gets a fresh chance.

If a short background refresh starts a download and successive Bluetooth deliveries are saving safely, the refresh can finish while Bluetooth continues. Normal stall and stop checks still apply. New audio requests a separate speech pass that can run on battery. If iOS delivers that request while the library is busy or locked, Keeper asks for another opportunity at least 15 minutes later. New audio can bring the request forward. A full disk or unresolved recovery pauses these retries. Protected files wait for unlock. Charging runs still work through older audio and daily notes.

After sync or opening an archive, Keeper checks for new or changed recordings. A quick background sync can leave time to transcribe a clip. Switching apps normally gives an in-flight job a short window to finish. On iOS 26, **Today → Start a longer run** requests extra time for the current backlog. It can't start during a sync or storage check, because transcription waits until the archive is free. If either takes longer than 30 seconds or the iPhone locks, the run pauses and Keeper continues automatically later. iOS can also end a run, which it may show as **Task failed**. Saved transcripts are kept. The charging pass works oldest first. iOS chooses when to grant background time. All passes use the installed on-device speech engine. **Archive → Automatic transcription** shows the queue count, last run, and any engine or recording error. If speech permission is needed, open a recording and start a manual transcription to answer the prompt.

Keeper saves each finished recording and retries unfinished work on a later charging opportunity. If iOS prevents reading protected pages while locked, Keeper checks again after unlock. A manual transcript counts for the same recording revision and queues its day for a summary. When a recording grows, it becomes eligible again. **Today** groups passages by their recorded local date, including across midnight. Daily notes use Apple’s on-device Foundation Models when available and fall back to an extract of the day’s passages. Search the notes in **Today**, or search passage text from **Recordings**.

## Transcription language

**Archive → Speech model → Transcription language** sets the default for new automatic and manual transcriptions: **iPhone language** (the earlier behaviour, which falls back to US English when the iPhone's language has no engine), **English** or **Spanish**. A recording's screen has its own **Language** picker (**Default**, **English** or **Spanish**) that wins over the default. Keeper reads both when a recording is transcribed. Choosing a language never changes a saved transcript: tap **Transcribe** on that recording to redo it, and the recording shows the language its saved transcript was made in. Recordings already transcribed are not queued again. The choices live in `Keeper settings/transcription-language.json` under Application Support, not in the transcript store.

A chosen language never quietly becomes another one. On iOS 26, Archive shows and offers to download Apple's model for the chosen language, or says it is unavailable; Apple's AssetInventory performs the download after you tap it, and Keeper itself downloads nothing. On iOS 18–25, Archive shows whether an installed on-device recognizer for that language is available, or why not. Before exporting audio, automatic transcription checks each recording's own language. A recording whose language has no installed engine is skipped and keeps its place in the queue, and its reason shows in **Automatic transcription**; the other recordings are still transcribed. Such recordings alone don't ask iOS for charging time. A recording waiting only on an installed recognizer that is temporarily unavailable still does, but Keeper retries it at most once every 30 minutes while charging. Keeper looks again when a sync commits, the iPhone unlocks, a language choice changes, a model download ends, or Keeper returns to the foreground.

Owner checks (synthetic audio only, never a real conversation):

1. Make a Spanish text-to-speech clip on the Mac: `say -v Paulina -o es-sample.aiff "La biblioteca abre a las nueve de la mañana."` (any Spanish voice from `say -v "?"` works) then `afconvert -f WAVE -d LEI16@16000 -c 1 es-sample.aiff es-sample.wav`. In `ios/PendantTranscripts`, run `PENDANT_SPANISH_CLIP=$PWD/es-sample.wav swift test --filter SyntheticSpanishClipTests` on macOS 26 with Apple's Spanish speech model installed. Both the default and override cases should report a Spanish transcript containing "biblioteca".
2. On iOS 26, set **Transcription language** to **Spanish**. **Speech model** should name the Spanish model (not English); tap **Download speech model** and wait for "Spanish speech model installed".
3. On an iOS 18–25 device, set **Spanish** and read the speech-model line: either "On-device Spanish recognizer installed (es_…)" or the reason it is not used.
4. Play the clip from the Mac near the Pendant, sync, and open the recording. With the default set to **Spanish**, tap **Transcribe**: the recording should show "Transcribed in Spanish". Set the default back to **English**, set the recording's **Language** to **Spanish**, and transcribe again: it should show Spanish again.

## Meeting notes through Shortcuts

The owner's setup steps are in the [guide](../../docs/guide.md#taking-a-meeting-to-another-app). If a build contains the [signed Keeper Notes template](Shortcuts/README.md), the setup screen offers **Add to Shortcuts** instead of the manual steps.

Each run picks at most one work-like conversation from the past 24 hours, starting after opt-in and ending at least two minutes ago. It uses the transcript already on the phone. Late audio can change grouping. Private, unverified, imported, stale and oversized transcripts stay out. The save action rechecks the source and matches the exact original request within an hour. The phone keeps up to 128 requests (times, fingerprint, token and any draft) in a protected folder excluded from backup. It does not automatically resend an overlapping meeting if the shortcut stops, the model fails or the transcript changes. The manual option above remains available.

## Day-one checks

1. Keep Keeper installed, leave Limitless closed, and check that **Automatic sync** is on after the first manual completion. Confirm the displayed storage percentage and the last result.
2. Leave Keeper using the Home gesture and lock the phone normally. When you next open Keeper, check **Last auto-sync**, **Last sync**, and any missing ranges. Keeper stops an active transfer when file protection changes. A later check can use an already-open archive while its protected files are accessible. If iOS prevents a write or readback, Keeper waits for unlock. After restarting the phone, unlock it once.
3. When the Pendant has been out of range and returns, check that new audio eventually appears in **Recordings**. If the app was force-quit from the app switcher, open it again. Bluetooth must be on, and Keeper needs Bluetooth permission. Check **Settings → General → Background App Refresh**. Low Power Mode can disable refresh and delay the next check.
4. If Keeper shows a recovery warning, keep the original recorder nearby and follow [the recovery steps in the guide](../../docs/guide.md#when-something-goes-wrong). On a full iPhone, free space and tap **Retry after freeing space**. Check **Archive** and play a new recording before relying on unattended capture.
5. After syncing a spoken recording, check **Archive → Automatic transcription**, connect the iPhone to power, and leave Keeper using the Home gesture. At a later check, look for a new **Last run** time and a smaller queue. If an engine is unavailable, follow the speech-model or permission steps under **First iPhone check** and check again after a charging opportunity.
6. In **Today**, open the recording’s day, read the summary, tap a recognizable passage, and press **Play**. Verify that playback starts at the words you selected. Open **Recordings → Search** and check the same passage there.

7. Conversation cards on Today: after a charging run that transcribed a spoken day, open that day in **Today** and check that its conversation cards show above the daily note, and that tapping a card plays from its first passage. Check that daily notes, passage playback and search still work as in step 6.

8. Reminders: after an overnight charge that transcribed a spoken day (synthetic speech only), open **Reminders** and check that suggested to-dos appear under **Suggested** with the tab's badge counting them. Tap **Accept** on one and check that it moves into a day group (or **No date**) and the badge drops by one; **Dismiss** another and check that it disappears and doesn't come back after the next charge.
9. Tap a suggested or accepted to-do and press the play button under **Heard in**: the recording opens at the words it was heard in, also for a recording whose audio was moved to iCloud. Mark that recording **Private** in Recordings, return to the to-do and check that it shows only the time it was heard, with no words; an undecided suggestion from it disappears.
10. Tap **New**, add a to-do with a due date and time, and check that it lands in the right day group. Open it, change its words, list and due date, then clear the due date; tick its checkbox and check that it moves to **Done**, then untick it there and check that it comes back. In **Lists**, create, rename and delete a list and check that its to-dos move to Keeper's own list.
11. With one day marked Private and suggestions from another day waiting, force-quit Keeper, lock and unlock the iPhone, and open **Reminders**: the other day's suggestions show and the badge counts them (they aren't hidden as Private). Filter to one list, open a suggestion, clear its words and tap **Dismiss**: it is turned down without asking for words. Open another, change its list in the details and tap **Save**: the sheet closes only after the change is saved, never while the list filter no longer shows it.
12. Open **Archive → Private time**, tap **Pause**, speak a synthetic sentence near the Pendant and check that the screen shows the start time and says the Pendant keeps recording. Force-quit Keeper, restart the iPhone, open Keeper and check that the same pause is still on. Tap **Resume**, sync and transcribe: the audio plays in **Recordings**, its page says a pause keeps it Private, and Ask and the recaps leave its words out. Remove the pause under **Archive → Private time** and check that the words come back.
13. Pause again, set the iPhone's clock back an hour in Settings, speak, and sync. Diagnostics says the Pendant's clock update was skipped, and Today says the clock changed. Turn **Set Automatically** back on, tap **Resume** and sync: the words are left out of Ask and the recaps, and the pause has the right times.

A pause is stored in the Private marks file as schema 5. A build from before Pause can't read that file, so it treats every recording as Private and doesn't change the file. Removing every pause in the newer build writes schema 4 again.

## If the Pendant was left downloading

Another app, such as Limitless, or an earlier session can leave the Pendant in a download mode with no Keeper sync in the journal. If the preflight status reply matches Keeper's request, is otherwise valid, reports consistent storage values (the same check the ordinary preflight applies), and reports a known download mode (1 BLE batch, 2 BLE realtime or 3 Wi-Fi), Keeper does the following:

1. It records `foundDownloadsOn` in the journal.
2. It sends one stop, the same command it uses for cleanup.
3. It asks for status again.

Keeper continues only when a matching reply confirms downloads are off; it then records `downloadsOnStopConfirmed`. The ordinary sync follows, with its own journal entry before the batch. If the Pendant doesn't confirm, the attempt ends and records `downloadsOnStopUnconfirmed`, and automatic sync backs off as for any other failure. An unknown mode, or a reply that is otherwise invalid, is refused as before and gets no stop.

Each sync attempt sends at most one recovery stop. That limit is separate from the normal stop that ends a batch Keeper journaled, which it never counts. A recovered attempt that goes on to sync therefore sends two stops: the recovery stop before any batch, then its own batch's stop.

Pages that arrive during recovery are never saved, acknowledged or freed; the following batch delivers them again. Recovery lasts until Keeper journals the batch, including the wait for the archive to be ready after downloads are confirmed off. Keeper then discards any partly received message, so later fragments cannot complete it. Nothing that arrives is saved until the Pendant has acknowledged the batch's START, and Keeper records that acknowledgement in the sync journal first. Pages can arrive before that acknowledgement. Keeper holds them in memory and saves them in order once the acknowledgement is recorded. Each one is checked as it arrives, as on `main`: a page that conflicts with the archived copy, does not verify or does not belong to the batch locks storage freeing at once. It holds at most 1024 Bluetooth notifications or 512 KiB before the acknowledgement, counting fragments of unfinished pages too. These are memory limits; how often a real sync would reach them has not been measured. Past that, the batch stops, nothing from it is kept, and the pages stay on the Pendant for the next sync. If the START fails or the batch stops first, the held pages are discarded. A batch whose START is never acknowledged locks storage freeing until the trial is run again, even if nothing was held, because pages may have arrived and been discarded unread. The sync journal marks every batch as unverified from before its START until Keeper has checked everything that arrived early and the archive has saved it. If saving fails, the connection drops first or a page arrives damaged, the batch stays unverified and storage freeing locks. If Keeper closes or crashes while a batch is still unverified, the next launch locks storage freeing before it touches that batch, even before the archive opens or while the iPhone is locked. A START write that fails before anything is sent does not lock. If a finished sync cannot be closed in the journal, syncing waits with a Retry button until it can. If the storage-freeing lock is saved but cannot be applied yet, for example because something other than the permit file sits in its place, syncing continues and storage freeing stays locked; Keeper renames such an entry aside and never deletes it. If the iPhone is full at launch, Keeper still stops an interrupted batch. While such a lock waits, a pending check of an earlier storage-free request waits too, and Sync now copies recordings as usual. A damaged fragment locks it too. Any partly received message that does not complete normally, whether dropped at a batch's START or STOP, at the limit above, when the attempt ends or the link closes, or still open when Keeper is about to free storage or pass the storage trial, locks storage freeing until the trial is run again. Keeper does not look inside it. After recovering from downloads left on, a qualified Pendant therefore usually needs the storage trial again. The supervised path requires owner confirmation of the storage-free trial. The separate Auto-free Pendant space switch is off by default. If background time runs out, or the START write fails, the batch is stopped and nothing that arrives during that stop, or on a later connection made to stop it, is kept. That stop only cleans up: it frees no Pendant storage. Nothing that arrives before a batch, such as during the status check, is saved either. A malformed fragment during recovery ends the attempt and its bytes are never written to the archive. Diagnostics list only its header values (index, sequence and count) and, for every other field, the field number, wire type and length.

**Downgrade risk.** Builds before this change cannot read a journal that contains `foundDownloadsOn`, `downloadsOnStopConfirmed` or `downloadsOnStopUnconfirmed`. Such a build keeps a copy as `sync-journal-unreadable-<UUID>.json`, starts a new journal with only a possibly active batch to stop, and loses the sync history and outstanding ranges from view. Reinstalling the newer build does not bring them back automatically. After a recovery event is written, do not install an older build.

**Downloads set aside.** When the owner sets an unfinished download aside, its record moves as it is from `active` to the `setAside` list in `sync-journal.json`, in one write, and the remembered Pendant is cleared. It never becomes an outcome. Choosing that Bluetooth ID again moves it back before anything is sent, so the usual stop and check come first. An older build doesn't know `setAside`. It removes the storage trial's permit, so a new trial is needed, and finds Auto-free saved as off. It drops the list at its next journal write, so the old ID could then sync without its recovery. A pending storage-free request can't be set aside, because Core's `state.json` holds only one for the whole archive.

Each set-aside entry is read on its own. A damaged one still blocks its Bluetooth ID if that can be read, as a batch with unknown pages. If one ID is listed twice, the first entry that names its pages stays. An entry that shares its sync's ID with another record gets a new one. An entry for the ID of a possibly active batch is dropped, because that batch already blocks it; if that batch's pages are unknown, it takes them from the entry. Any of these keeps the original as `sync-journal-unreadable-<UUID>.json`, locks storage freeing and leaves every other record as it was.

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

### Counts from the recording scan

Diagnostics includes counts from the most recent recording scan beside the archive day totals. Compare the checked count to the page count before drawing conclusions. These are archive folder dates, which can fall back to the day of receipt. Device-only pages have known non-audio chunk tags. Audio fields can contain control flags without packets. Unknown layouts stay separate from marked encryption. No device settings, stored recordings or storage-freeing rules are changed by these checks.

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
