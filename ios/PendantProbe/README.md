# Pendant Probe M2

`PendantProbe` is a separate iOS app and scheme with its own bundle identifier.
It connects only after the operator selects a matching peripheral. It looks for
already connected Pendants first and falls back to a service-filtered scan of up
to 30 seconds. It discovers the service list, then reads Battery Level and
Firmware Revision where the standard characteristics are readable. The app
disconnects after the reads. A missing optional characteristic gives a partial
result. A missing Pendant service or a Bluetooth read error fails the trial.
The USB report retains the service list and values already observed, along with
any error during disconnect.

The build contains no PendantCore, characteristic writes, subscriptions,
AccessorySetupKit, status query, audio download, or ACK path. The linkage build
phase checks for forbidden symbols and selectors and runs the existing
networking check. The app saves its report locally for USB file sharing.

## Offline verification

Run the `PendantProbe` scheme's tests on an iOS 18 or newer simulator. The
simulator app uses a backend with Bluetooth disabled and the tests use a fake
radio. The tests exercise consent, existing connections, scan fallback, explicit
selection, malformed values, partial results, cancellation, timeouts, and
report serialization.

```sh
xcodebuild -project ios/PendantProbe/PendantProbe.xcodeproj \
  -scheme PendantProbe -destination 'platform=iOS Simulator,id=SIMULATOR_ID' test

xcodebuild -project ios/PendantProbe/PendantProbe.xcodeproj \
  -scheme PendantProbe -configuration Release -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

The generic build compiles the device-only CoreBluetooth adapter without
installing it. See the [protocol source review](../../docs/m2-protocol-review.md)
for the open hardware questions.

## First hardware trial

Proceed after two archive backups have been verified, the official Limitless
sync shows nothing pending, and Tina explicitly approves the trial. Review the
protocol citations independently before starting. Preserve the existing bond and
run this on the iPhone that already uses the Pendant.

1. Build and install the `PendantProbe` scheme on that iPhone. Keep the app in
   the foreground. Confirm both items in the app, then tap **Find Pendant**.
2. Select your Pendant from the displayed candidates. Prefer **Already connected
   to iPhone** when it appears. If you cannot identify the device, tap
   **Stop probe**.
3. If iOS asks to pair, cancel the prompt and tap **Stop probe**. Stop if the
   official app's connection changes or if any other unexpected behavior occurs.
4. Wait for the result. Tap **Save USB report**. Copy the JSON using Finder’s
   **Files** tab. Check the route, service list, battery, firmware, and disconnect
   confirmation. A partial result retains the fields the probe actually read.
