# Pendant Keeper M1

M1 exercises storage on an iPhone with deterministic diagnostic pages. The
Bluetooth section stays inactive. The project uses the local PendantCore
package, targets iOS 18 and has no signing team configured.

## Build and test on a Mac

Open `PendantKeeper.xcodeproj` in Xcode. Run the `PendantKeeper` scheme's tests
on an iOS 18 or newer simulator. The app build runs the networking linkage
check against its executable. The tests check the fixture format and verify
that restarting and exporting preserves the committed pages.

Before installing on an iPhone, record the Mac model, macOS and Xcode versions,
the iPhone model and iOS version, and the signing team you chose. Select that
team under Signing & Capabilities. Use the normal `PendantKeeper` scheme for
the storage tests.

## Locked-phone storage

1. Open the app and select **After first unlock**. Start a capture and allow
   at least one page to commit. Lock the phone while the capture is active.
   Leave it locked for about 20 seconds, then unlock it. Stop the trial if it
   is still running.
2. Tap **Prepare USB export**. Repeat with **Unless open**, which has its own
   archive and report.
3. Copy the two export folders over USB from the app's file-sharing area to
   the PC or Mac. Open each `report.json`. Compare the committed page count and
   the observed protection class. Check for an actual
   `protected-data-unavailable` event and subsequent `committed` events. A
   `background-time-expired` event or absence of lock-time execution may make
   the run inconclusive. With **Unless open**, the boundary should report
   protected data while new captures can still commit during the available
   execution window. After unlocking, the archive should be ready.

## Interrupted capture

1. Note the committed count, start capture and wait for at least one more
   committed page. Stop the process mid-capture with Xcode Stop or by
   force-quitting the app. Relaunch and wait for the archive to reopen.
2. Confirm the committed page count did not fall below the count observed
   before stopping. The app re-reads each committed page and checks its
   deterministic bytes and contiguous index on open. A final page may have
   committed before its event was written.
3. Repeat ten times using both interruption methods. Prepare a USB export.
   From the repository root, run
   `python archive_verify.py scan "path/to/copied-export" --out "path/to/verification-report"`.
   Choose a report directory outside the export. Check `snapshot.committedPages`
   against the exact number of `.page` files in the export. Keep the resulting
   report and manifest with the test evidence.

## Provisioning

Select `PendantKeeper-Provisioning`. Its app manifest includes the
`bluetooth-central` background mode. With the chosen signing team and explicit
installation approval, attempt to install and open the build. Record either
success or the exact signing or installation error. If installed, prepare a
USB export and confirm its report lists `bluetooth-central`. Opening the app
still runs the synthetic storage screen.
