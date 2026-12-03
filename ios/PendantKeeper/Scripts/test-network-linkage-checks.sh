#!/usr/bin/env bash
# Self-test for both linkage checks, on synthetic macOS executables built here. Nothing is run and
# nothing contacts the network.
#   - check-network-linkage.sh (build without KEEPER_AI_NETWORK) passes an app with no networking and
#     fails one that links URLSession from any object.
#   - check-ai-network-linkage.sh (default build) passes networking from PendantModelsTransport.o only,
#     named by full path and holding only that module's symbols, and fails it from any other object,
#     from an object of that name elsewhere or from another module, from a linked CFNetwork, or a
#     networking import no checked object accounts for.
#   - check-network-sources.sh fails runtime lookups (NSClassFromString, dlsym, dlopen, objc_getClass,
#     NSSelectorFromString) and networking class names in code or strings outside the allowed folder.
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
# The app's AI networking module reaches URLSession through Foundation and links no CFNetwork; the
# synthetic objects do the same (swiftc would otherwise autolink CFNetwork on macOS). A case below
# links CFNetwork on purpose.
no_cfnetwork=(-Xfrontend -disable-autolink-framework -Xfrontend CFNetwork)
compile() { /usr/bin/xcrun swiftc -parse-as-library "${no_cfnetwork[@]}" -c "$@"; }
cd "$work"
/usr/bin/xcrun swiftc -c main.swift App.swift -module-name SyntheticApp
compile Net.swift -module-name PendantModelsTransport -o PendantModelsTransport.o
cp PendantModelsTransport.o Elsewhere.o
link() { local out=$1; shift; /usr/bin/xcrun swiftc "$@" -o "$out"; printf '%s\n' "$@" > "$out.LinkFileList"; }

# A library loaded from the bundle's Frameworks folder, as Xcode makes for package products in test builds.
mkdir -p Frameworks
/usr/bin/xcrun swiftc -emit-library "${no_cfnetwork[@]}" Net.swift -module-name ElsewhereNet -o Frameworks/libElsewhereNet.dylib -Xlinker -install_name -Xlinker @rpath/libElsewhereNet.dylib
/usr/bin/xcrun swiftc -emit-library App.swift -module-name QuietLib -o Frameworks/libQuietLib.dylib -Xlinker -install_name -Xlinker @rpath/libQuietLib.dylib

# The permitted object is named by full path, as the build phase names it.
export KEEPER_AI_NETWORK_MODULE_OBJECT="$work/PendantModelsTransport.o"
# An object with the permitted file name, but elsewhere, and one at the permitted path from another module.
mkdir -p impostor-dir wrongmodule-dir
compile Net.swift -module-name ImpostorNet -o impostor-dir/PendantModelsTransport.o
compile Net.swift -module-name ImpostorNet -o wrongmodule-dir/PendantModelsTransport.o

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

# The permitted file name alone is not enough: the object must be at the permitted path.
link impostor "$work/main.o" "$work/App.o" "$work/impostor-dir/PendantModelsTransport.o"
expect fail bash "$scripts/check-ai-network-linkage.sh" impostor impostor.LinkFileList
# At the permitted path, an object from another module fails the module identity check.
link wrongmodule "$work/main.o" "$work/App.o" "$work/wrongmodule-dir/PendantModelsTransport.o"
expect fail env KEEPER_AI_NETWORK_MODULE_OBJECT="$work/wrongmodule-dir/PendantModelsTransport.o" \
    bash "$scripts/check-ai-network-linkage.sh" wrongmodule wrongmodule.LinkFileList
# A relative permitted path is refused.
expect fail env KEEPER_AI_NETWORK_MODULE_OBJECT=PendantModelsTransport.o bash "$scripts/check-ai-network-linkage.sh" transport transport.LinkFileList
# CFNetwork is a networking library, whoever links it.
link cfnetwork "$work/main.o" "$work/App.o" "$work/PendantModelsTransport.o" -Xlinker -framework -Xlinker CFNetwork
expect fail bash "$scripts/check-ai-network-linkage.sh" cfnetwork cfnetwork.LinkFileList

# Source scan: runtime lookups leave no import, so the sources are read.
sources=$work/sources
make_tree() {
    rm -rf "$sources"
    mkdir -p "$sources/App" "$sources/Package/Sources/Module" "$sources/Package/Sources/Transport"
    cat > "$sources/App/App.swift" <<'SWIFT'
// Comments may name URLSession and NSClassFromString freely.
/// So may doc comments: dlsym, objc_getClass.
import Foundation
struct Quiet { let value = 42 }
SWIFT
    cat > "$sources/Package/Sources/Module/Module.swift" <<'SWIFT'
public func quiet() -> Int { 1 }
SWIFT
    cat > "$sources/Package/Sources/Transport/Net.swift" <<'SWIFT'
import Foundation
let session = URLSession(configuration: .ephemeral)
let lookedUp: AnyClass? = NSClassFromString("NSURLSession")
SWIFT
}
scan() { bash "$scripts/check-network-sources.sh" --allow "$sources/Package/Sources/Transport" "$sources/App" "$sources/Package/Sources"; }
plant() { make_tree; mkdir -p "$(dirname "$sources/$1")"; printf '%s\n' "$2" >> "$sources/$1"; scan; }
make_tree
expect pass scan
expect fail plant App/App.swift 'let c: AnyClass? = NSClassFromString("NSURLSession")'
expect fail plant App/App.swift 'let c: AnyClass? = NSClassFromString(["NSURL", "Session"].joined())'
expect fail plant Package/Sources/Module/Module.swift 'let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "socket")'
expect fail plant Package/Sources/Module/Module.swift 'let handle = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", 0)'
expect fail plant App/App.swift 'let c: AnyClass? = objc_getClass("NSURLSession") as? AnyClass'
expect fail plant App/App.swift 'let s = NSSelectorFromString("dataTaskWithURL:")'
expect fail plant App/App.swift 'let s = Selector("dataTaskWithURL:")'
expect fail plant App/App.swift 'let name = "NSURLSession"'
expect fail plant App/App.swift 'let name = "__NSCFURLSessionConnection"'
expect fail plant App/App.swift 'let parts = ["NW", "Connection"]; let other = "NWConnection"'
expect fail plant App/App.swift 'let task: URLSessionDataTask? = nil'
expect pass plant App/App.swift '// NSClassFromString("NSURLSession") in a comment'
expect fail plant App/ObjC/Lookup.m 'void *h = dlopen("libnetwork.dylib", 0);'

[ "$failures" -eq 0 ] || { echo "$failures linkage self-test(s) failed" >&2; exit 1; }
echo "linkage check self-test passed (29 cases)"
