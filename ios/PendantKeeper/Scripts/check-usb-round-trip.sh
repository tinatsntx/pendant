#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

sandbox="$(mktemp -d)"
trap 'rm -rf -- "$sandbox"' EXIT
export PENDANT_USB_TEST_EXPORT="$sandbox/export"
swift test --package-path ios/PendantKeeper --filter SyntheticArchiveTests.testWriteSyntheticDayForVerifier
python3 -m unittest discover -s tests -p test_pendant_usb_export.py -v
