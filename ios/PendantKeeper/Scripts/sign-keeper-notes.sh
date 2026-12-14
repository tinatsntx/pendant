#!/bin/bash
# Run once on an iCloud-signed-in Mac. This never launches or executes a shortcut.
set -euo pipefail
cd "$(dirname "$0")"
target="../Shortcuts/Keeper Notes.shortcut"
if [[ -e "$target" || -L "$target" ]]; then
    echo "Keeper Notes already exists. No changes made." >&2
    exit 1
fi
python3 -B test_keeper_notes.py
work="$(mktemp -d)"
trap 'rm -f "$work/template.shortcut" "$work/Keeper Notes.shortcut"; rmdir "$work"' EXIT
python3 -B keeper_notes.py "$work/template.shortcut"
plutil -lint "$work/template.shortcut"
/usr/bin/shortcuts sign --mode anyone --input "$work/template.shortcut" --output "$work/Keeper Notes.shortcut"
test -s "$work/Keeper Notes.shortcut"
cp -n "$work/Keeper Notes.shortcut" "$target"
echo "Saved the signed Keeper Notes shortcut. Check the actions on iPhone before shipping."
