# Pendant Keeper

Pendant Keeper copies the full page range reported by an already-paired Limitless Pendant. It archives the original bytes and verifies them locally. Repeat syncs skip matching copies and preserve differing bytes separately. If a download is interrupted, Keeper confirms that the batch is off before starting another one. Sync never sends a deletion acknowledgement.

- **Sync** shows the current page count, transfer rate, estimated time remaining, and the most recent result.
- **Recordings** groups playable audio by day. Open a recording to play it, share audio, or transcribe it on the iPhone. Tap a transcript segment to seek. **Search** opens a recording at the matched passage.
- **Archive** shows saved pages and evidence that needs review. **Export archive** copies raw pages, the ledger, and integrity manifests to Files. The synthetic storage tools are under **Diagnostics**.

The archive, derived audio, and transcript library are stored in Application Support and excluded from iCloud backup. Speech recognition uses installed on-device capabilities. If the requested language is unavailable on-device, Keeper reports that and leaves the recording available for playback. Speech asset installation is disabled.

## Build and install in Xcode

Open `ios/PendantKeeper/PendantKeeper.xcodeproj` from `ios/keeper-app` in Xcode 26 or later. The app targets iOS 18 or later. In **Xcode → Settings → Accounts**, select the Apple Account for your signing team. In the **PendantKeeper** app target under **Signing & Capabilities**, enable **Automatically manage signing** and select your existing team for Debug and Provisioning. Keep that selection local. Both schemes use `com.tinatsntx.pendantkeeper`. If Xcode requires a different bundle ID, use the same ID for both schemes before your first install. A free Personal Team profile expires after seven days.

Select the **PendantKeeper** scheme and your iPhone. Complete the iPhone trust and Developer Mode prompts if Xcode asks, then choose **Product → Run**. The **PendantKeeper-Provisioning** scheme is also available for checking provisioning. Both schemes include the same features.

For a simulator test, run this from the repository root.

```sh
xcodebuild -project ios/PendantKeeper/PendantKeeper.xcodeproj \
  -scheme PendantKeeper -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -derivedDataPath build/DerivedData test
```

## First iPhone check

1. Open Keeper with your iPhone unlocked and the already-paired Pendant nearby. Close Limitless. In **Sync**, tap **Sync now** and choose your Pendant if prompted. Allow Bluetooth access. Keep Keeper in the foreground for the first sync. Check **Last sync** for the reported page range, result, and new-page count. If Keeper reports that the batch may still be active, use **Stop interrupted sync** before trying again.
2. Open **Recordings**, select a recording, and play it. Try pausing and seeking. Check that the date and audio match what you expected.
3. On one short recording with speech, tap **Transcribe** and allow speech recognition if prompted. Tap a transcript segment and check where playback resumes. Search for a short phrase from that recording and check that the result opens at the passage.
4. In **Archive**, tap **Export archive**. Copy the folder from **Files → On My iPhone → Pendant Keeper → Exports** using Files or Finder file sharing. From the repository root on the computer, run the commands below with a report path outside the copy.

```sh
python3 archive_verify.py scan "/path/to/copied-export" --out "/path/to/verification-report"
python3 archive_verify.py check-copy "/path/to/copied-export/export-manifest.json" "/path/to/copied-export"
python3 archive_verify.py check-copy "/path/to/copied-export/raw-manifest.json" "/path/to/copied-export/raw"
```

The full export check lists the manifest itself as an extra file. The raw check should report no extra files. The export contains the raw archive. Playable audio can be shared from recording details.

## Known unverified items

Keeper's integrated build still needs a signed install with the selected team, a first full sync against the physical Pendant, playback of real Pendant pages, and recognition with the iPhone's installed speech assets. Sustained sync while locked or out of range also needs physical testing. The simulator uses synthetic pages and validates the sync state machine, archive export, and app builds. The generic iOS build compiles with signing disabled.
