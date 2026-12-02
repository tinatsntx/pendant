# Pendant Keeper

Pendant Keeper copies recordings from an already-paired Limitless Pendant to the iPhone. It saves the original page bytes, verifies their hashes and tracks gaps in the page range the Pendant reported. A matching replay counts as already archived. Differing or unverified bytes are kept for review. Keeper can request status and start or stop a batch download. Deletion acknowledgements are compiled out, so syncing leaves the Pendant’s copy in place.

- **Sync** shows transfer progress, the last result and outstanding page ranges.
- **Recordings** groups playable audio by day. Open a recording to play, seek, change speed, share audio or transcribe. Search a transcript to jump to a passage.
- **Archive** shows saved pages, evidence needing review, speech model status on iOS 26, and the export to Files. **Diagnostics** shows recent journal events and the synthetic storage test.

The archive, derived audio and transcripts stay in Application Support and are excluded from iCloud backup. Recognition runs on the iPhone. On iOS 26, tapping **Download speech model** asks Apple’s system service to install the language model. Viewing model status does not start the download.

## Install from Xcode

1. On the Mac, open `ios/PendantKeeper/PendantKeeper.xcodeproj` from the `ios/keeper-app` checkout in Xcode 26. The iPhone must run iOS 18 or later.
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

## If sync stops midway

Relaunch Keeper with the original Pendant nearby and the iPhone unlocked. Keeper reads its journal and attempts to stop a possibly active batch on a fresh connection. If the warning persists, tap **Stop interrupted sync**. **Check on a fresh connection** requests the recorder’s status. If asked to identify the original recorder, select it only if you recognize it. Once Keeper confirms downloads are off, tap **Sync now** again. It verifies pages already saved and shows any ranges still outstanding. After a storage error, free space and use **Retry after freeing space**.

## Verification limits

The simulator exercises sync, interruption, storage faults and export with synthetic data. An unsigned generic iOS build checks device compilation and networking linkage. A signed install with your team, actual Pendant transfer and recovery, real audio playback, speech model installation and recognition, search alignment by ear, locked or background operation, and the phone-to-PC export round trip still need an owner-run check.
