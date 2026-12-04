#!/usr/bin/env bash
# Source check for networking outside the AI networking module (docs/keeper-ai-design.md §4.1).
# The linkage checks read the symbols each object imports, and a runtime lookup leaves none: code
# could reach URLSession with NSClassFromString("NSURLSession"), objc_getClass, dlsym or dlopen and
# import nothing. So every source file the app builds is scanned, except the AI networking module
# (the --allow folder): none may use a runtime lookup API or name a networking class, in code or in a
# string literal. Lines that are only a comment are skipped.
# Not covered: Foundation's general URL loaders (Data(contentsOf:), String(contentsOf:) and the like)
# fetch an http URL they are given and import no networking symbol. The app reads its own files with
# them on file URLs in many places, so they are allowed here; the model layer is held to a stricter
# rule by swift test (theModelLayerUsesNoURLLoaders). See PendantModels/Transport/README.md. Usage:
#   check-network-sources.sh [--allow DIR] SOURCE_DIR...
set -euo pipefail

allowed=
if [ "${1:-}" = "--allow" ]; then
    [ -d "${2:-}" ] || { echo "error: the allowed folder ${2:-} does not exist" >&2; exit 1; }
    allowed=$(cd "$2" && pwd -P)
    shift 2
fi
[ "$#" -gt 0 ] || { echo "error: provide at least one source folder" >&2; exit 1; }

runtime_lookup='NSClassFromString|NSSelectorFromString|NSProtocolFromString|objc_getClass|objc_getMetaClass|objc_getRequiredClass|objc_lookUpClass|objc_getProtocol|objc_copyClassList|objc_getClassList|dlsym|dlvsym|dlopen|CFBundleGetFunctionPointerForName|CFBundleGetDataPointerForName|CFBundleLoadExecutable'
network_names='NSURLSession[A-Za-z]*|URLSession[A-Za-z]*|NSURLConnection|NSURLDownload|NSURLRequest|URLRequest|NSURLProtocol|URLProtocol|NWConnection|NWListener|NWBrowser|NWPathMonitor|NWEndpoint|NWParameters|CFNetwork|CFHTTP[A-Za-z]*|CFReadStreamCreateForHTTPRequest|CFStreamCreatePairWithSocket[A-Za-z]*|CFSocket[A-Za-z]*|CFHost[A-Za-z]*|WKWebView|nw_[a-z_]+|getaddrinfo'
# A string literal that holds a networking class name anywhere, such as "__NSCFURLSessionConnection".
in_string='"[^"]*(URLSession|URLConnection|URLProtocol|NWConnection|NWListener|NWBrowser|NWPathMonitor|CFNetwork|CFHTTP|CFSocket|WKWebView|nw_connection)[^"]*"'
pattern="\\b(${runtime_lookup}|${network_names})\\b|\\bSelector\\(\\s*\"|${in_string}"

files=0
failed=0
for root in "$@"; do
    [ -d "$root" ] || { echo "error: missing source folder $root" >&2; exit 1; }
    while IFS= read -r -d '' file; do
        real="$(cd "$(dirname "$file")" && pwd -P)/$(basename "$file")"
        if [ -n "$allowed" ]; then
            case "$real" in "$allowed"/*) continue ;; esac
        fi
        files=$((files + 1))
        if matches=$(grep -nE "$pattern" "$file" | grep -vE '^[0-9]+:[[:space:]]*(//|/\*|\*)'); then
            echo "error: $file uses a networking class or a runtime lookup outside the AI networking module:" >&2
            head -n 5 <<< "$matches" >&2
            failed=1
        fi
    done < <(find "$root" -type f \( -name '*.swift' -o -name '*.m' -o -name '*.mm' -o -name '*.c' -o -name '*.cc' \
        -o -name '*.cpp' -o -name '*.h' \) -print0)
done
[ "$files" -gt 0 ] || { echo "error: no source files found to check" >&2; exit 1; }
[ "$failed" -eq 0 ] || exit 1
echo "Pendant Keeper networking source check passed: $files files, no networking or runtime lookups${allowed:+ outside $(basename "$allowed")}"
