#!/usr/bin/env bash
set -euo pipefail

executable=${1:?Provide the built PendantProbe executable}
test -f "$executable"
symbols=$(/usr/bin/xcrun nm -a "$executable")
strings=$(/usr/bin/strings -a "$executable")
libraries=$(/usr/bin/xcrun otool -L "$executable")

if /usr/bin/grep -Eq 'PendantCore|AccessorySetupKit' <<< "$symbols"$'\n'"$libraries"; then
    echo "error: The probe links a protocol or accessory management module" >&2
    exit 1
fi
if /usr/bin/grep -Eq 'writeValue:for(Characteristic|Descriptor):|setNotifyValue:forCharacteristic:|removeAccessory:|DownloadFlashPages|AcknowledgeProcessedData|SetServerPublicKey' <<< "$strings"; then
    echo "error: The probe contains a write, subscription, or device command" >&2
    exit 1
fi
echo "Pendant Probe read-only linkage check passed"
