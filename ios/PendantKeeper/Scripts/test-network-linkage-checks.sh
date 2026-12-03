#!/usr/bin/env bash
# Self-test for both linkage checks, on synthetic macOS executables built here. Nothing is run and
# nothing contacts the network.
#   - check-network-linkage.sh (build without KEEPER_AI_NETWORK) passes an app with no networking and
#     fails one that links URLSession from any object.
#   - check-ai-network-linkage.sh (default build) passes networking from PendantModelsTransport.o only,
#     and fails it from any other object, or a networking import no checked object accounts for.
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/keeper-linkage.XXXXXX")
trap 'rm -rf "$work"' EXIT

cat > "$work/main.swift" <<'EOF'
print(appValue())
EOF
cat > "$work/App.swift" <<'EOF'
public func appValue() -> Int { 42 }
EOF
cat > "$work/Net.swift" <<'EOF'
import Foundation
public func makeSession() -> AnyObject { URLSession(configuration: .ephemeral) }
EOF
compile() { /usr/bin/xcrun swiftc -parse-as-library -c "$@"; }
cd "$work"
/usr/bin/xcrun swiftc -c main.swift App.swift -module-name SyntheticApp
compile Net.swift -module-name PendantModelsTransport -o PendantModelsTransport.o
cp PendantModelsTransport.o Elsewhere.o
link() { local out=$1; shift; /usr/bin/xcrun swiftc "$@" -o "$out"; printf '%s\n' "$@" > "$out.LinkFileList"; }

# A library loaded from the bundle's Frameworks folder, as Xcode makes for package products in test builds.
mkdir -p Frameworks
/usr/bin/xcrun swiftc -emit-library Net.swift -module-name ElsewhereNet -o Frameworks/libElsewhereNet.dylib -Xlinker -install_name -Xlinker @rpath/libElsewhereNet.dylib
/usr/bin/xcrun swiftc -emit-library App.swift -module-name QuietLib -o Frameworks/libQuietLib.dylib -Xlinker -install_name -Xlinker @rpath/libQuietLib.dylib

link clean "$work/main.o" "$work/App.o"
link transport "$work/main.o" "$work/App.o" "$work/PendantModelsTransport.o"
link elsewhere "$work/main.o" "$work/App.o" "$work/Elsewhere.o"

failures=0
expect() {
    local want=$1; shift
    local output
    if output=$("$@" 2>&1); then got=pass; else got=fail; fi
    if [ "$got" = "$want" ]; then echo "ok: $want: ${*##*/}: ${output##*$'\n'}"; else echo "FAILED: wanted $want, got $got: $*"; failures=$((failures + 1)); fi
}

expect pass bash "$scripts/check-network-linkage.sh" clean
expect fail bash "$scripts/check-network-linkage.sh" transport
expect fail bash "$scripts/check-network-linkage.sh" elsewhere
expect pass bash "$scripts/check-ai-network-linkage.sh" clean clean.LinkFileList
expect pass bash "$scripts/check-ai-network-linkage.sh" transport transport.LinkFileList
expect fail bash "$scripts/check-ai-network-linkage.sh" elsewhere elsewhere.LinkFileList
# A bundled library without networking passes; one with networking, or one that cannot be found, fails.
link quiet "$work/main.o" "$work/App.o" -L "$work/Frameworks" -lQuietLib -Xlinker -rpath -Xlinker @executable_path/Frameworks
printf '%s\n' "$work/main.o" "$work/App.o" > quiet.LinkFileList
expect pass bash "$scripts/check-ai-network-linkage.sh" quiet quiet.LinkFileList
link bundled "$work/main.o" "$work/App.o" -L "$work/Frameworks" -lElsewhereNet -Xlinker -rpath -Xlinker @executable_path/Frameworks
printf '%s\n' "$work/main.o" "$work/App.o" > bundled.LinkFileList
expect fail bash "$scripts/check-ai-network-linkage.sh" bundled bundled.LinkFileList
mkdir -p elsewhere-bundle && cp quiet elsewhere-bundle/quiet
expect fail bash "$scripts/check-ai-network-linkage.sh" elsewhere-bundle/quiet quiet.LinkFileList
# The executable imports networking, but the list given does not include the object that brought it.
printf '%s\n' "$work/main.o" "$work/App.o" > partial.LinkFileList
expect fail bash "$scripts/check-ai-network-linkage.sh" transport partial.LinkFileList
# An object the check cannot read fails the check rather than being skipped.
printf '%s\n' "$work/main.o" "$work/missing.o" > unreadable.LinkFileList
expect fail bash "$scripts/check-ai-network-linkage.sh" clean unreadable.LinkFileList

[ "$failures" -eq 0 ] || { echo "$failures linkage self-test(s) failed" >&2; exit 1; }
echo "linkage check self-test passed (11 cases)"
