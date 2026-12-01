# Pendant Keeper M1

M1 exercises storage on an iPhone with deterministic diagnostic pages. The
Bluetooth section stays inactive. The project uses the local PendantCore
package, targets iOS 18 and has no signing team configured.

## Build and test on a Mac

Open `PendantKeeper.xcodeproj` in Xcode. Run the `PendantKeeper` scheme's tests
on an iOS 18 or newer simulator. The app build runs the networking linkage
check against its executable. The tests check the fixture format and verify
that restarting and exporting preserves the committed pages.

From the repository root, find a simulator ID with
`xcodebuild -project ios/PendantKeeper/PendantKeeper.xcodeproj -scheme PendantKeeper -showdestinations`.
Then run the test action for that simulator:

```sh
xcodebuild -project ios/PendantKeeper/PendantKeeper.xcodeproj \
  -scheme PendantKeeper -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -resultBundlePath /tmp/PendantKeeper-M1.xcresult test
```

Choose a fresh result-bundle path for each run. Simulator tests use ordinary
filesystem operations. The phone runs provide the file-protection evidence.

To exercise the same USB export writer on a Mac or Linux without a phone, run
`bash ios/PendantKeeper/Scripts/check-usb-round-trip.sh` from the repository root.
The script uses Swift 6 and Python 3.11 or newer to export a synthetic day and
verify its manifest, page inventory and SHA-256 digests via `archive_verify.py scan`.

## Signing and installation

Record the Mac model, macOS and Xcode versions, and the iPhone model and iOS
version. Check [Apple's Xcode compatibility table](https://developer.apple.com/xcode/system-requirements/)
for device support. Use a passcode for the locked-phone trials.

In **Xcode → Settings → Accounts**, sign in with the Apple Account that owns
the testing team. In the **PendantKeeper** app target under **Signing &
Capabilities**, enable **Automatically manage signing** and select your
**Personal Team** or your existing paid team for Debug and Provisioning. Keep
the team selection local. The bundle ID is `com.tinatsntx.pendantkeeper`. If
Xcode reports that it is unavailable, choose a unique ID before the first run
and use that same ID for both schemes.

Connect the iPhone, select it as the destination, and complete Xcode's device
registration and the phone's trust and Developer Mode prompts if required.
Start with the normal `PendantKeeper` scheme. Record which team type you used.
Personal Team provisioning expires after seven days. Report the exact Xcode
message if a signing or provisioning step fails.

## Locked-phone storage

1. Launch the installed app from its icon for this test. Select **After first
   unlock**, start a capture and wait for at least one page to commit. Lock the
   phone while the capture is active. Leave it locked for about 20 seconds,
   then unlock it. Stop the trial if it is still running.
2. Tap **Prepare USB export**. Repeat with **Unless open**, which has its own
   archive and report.
3. Copy both export folders over USB from Finder's **Files** tab or Apple
   Devices' file-sharing area. Open each `report.json`. Use the latest
   `started` event's `runID` to find its lock and commit events. After unlock,
   check that the archive is ready and that `observedFileProtections` contains
   just the selected class. Expect
   `NSFileProtectionCompleteUntilFirstUserAuthentication` or
   `NSFileProtectionCompleteUnlessOpen`.
4. For each profile, require a `committed` event after the
   `protected-data-unavailable` notification with
   `systemProtectedDataAvailable` false. In that event, `closedPageRead`
   should be `readable` for **After first unlock** or `accessDenied` for
   **Unless open**. With **Unless open**, the archive also reports the paused
   boundary at lock. A notification alone is insufficient. If there is no
   qualifying commit before the background assertion expires, record the run
   as inconclusive and repeat.

## Interrupted capture

1. Note the committed count, start capture and wait for at least one more
   committed page. Stop the process mid-capture with Xcode Stop or by
   force-quitting the app. Relaunch and wait for the archive to reopen.
2. Confirm the committed page count did not fall below the count observed
   before stopping. The app re-reads each committed page and checks its
   deterministic bytes and contiguous index on open. A final page may have
   committed before its event was written.
3. Complete ten interruptions total, using both force-quit and Xcode Stop.
   Use Xcode Run to attach before testing Xcode Stop. Record the method and
   counts before and after each interruption. Prepare a USB export.
   From the repository root, run
   `python archive_verify.py scan "path/to/copied-export" --out "path/to/verification-report"`.
   Choose a report directory outside the export. Check `snapshot.committedPages`
   against the exact number of `.page` files in the export. Also verify the
   raw bytes against the manifest generated on the phone:

   ```sh
   python archive_verify.py check-copy "path/to/copied-export/raw-manifest.json" "path/to/copied-export/raw"
   ```

   Use full verification and require the expected page count, zero missing,
   changed or extra files, and a passing scan. Keep the resulting reports and
   manifests with the test evidence. Apply the same verification to the
   locked-phone exports.

## Provisioning

Select `PendantKeeper-Provisioning`. Its app manifest includes the
`bluetooth-central` background mode. With the chosen signing team and explicit
installation approval, attempt to install and open the build. Record either
success or the exact signing or installation error. If installed, commit at
least one synthetic page, stop capture, and prepare a USB export. Confirm its
report lists `bluetooth-central`. Opening the app still runs the synthetic
storage screen.
