#!/usr/bin/env bash
set -euo pipefail

executable=${1:?Provide the built PendantKeeper executable}
test -f "$executable"

libraries=$(/usr/bin/xcrun otool -L "$executable")
imports=$(/usr/bin/xcrun nm -u "$executable")

if grep -Eiq '/(CFNetwork|Network|WebKit)\.framework/|[[:space:]/]lib(curl|network)[^/[:space:]]*\.dylib' <<< "$libraries"; then
    echo "error: Pendant Keeper links a networking library" >&2
    exit 1
fi
if grep -Eiq 'NSURLSession|URLSession|NWConnection|[[:space:]]_(socket|connect|sendto|getaddrinfo)([[:space:]]|$)' <<< "$imports"; then
    echo "error: Pendant Keeper imports a networking API" >&2
    exit 1
fi
echo "Pendant Keeper networking linkage check passed"
