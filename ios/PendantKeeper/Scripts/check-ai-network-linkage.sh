#!/usr/bin/env bash
# Linkage check for the default build, with KEEPER_AI_NETWORK=YES (docs/keeper-ai-design.md §4.1,
# docs/iphone-app-plan.md rule 4). Networking may come only from the AI networking module,
# PendantModelsTransport. Every other object file linked into the app must import no networking API,
# the executable may import one only when that module brought it, and no networking library besides
# Foundation's URL loading may be linked. A build without the flag runs check-network-linkage.sh
# instead, which allows no networking at all.
set -euo pipefail

executable=${1:?Provide the built PendantKeeper executable}
shift
test -f "$executable"
[ "$#" -gt 0 ] || { echo "error: provide at least one link file list" >&2; exit 1; }
allowed_object=${KEEPER_AI_NETWORK_MODULE_OBJECT:-PendantModelsTransport.o}

network_imports='NSURLSession|URLSession|NWConnection|[[:space:]]_(socket|connect|sendto|getaddrinfo)([[:space:]]|$)'

libraries=$(/usr/bin/xcrun otool -L "$executable")
if grep -Eiq '/(Network|WebKit)\.framework/|[[:space:]/]lib(curl|network)[^/[:space:]]*\.dylib' <<< "$libraries"; then
    echo "error: Pendant Keeper links a networking library other than Foundation's URL loading" >&2
    exit 1
fi

allowed_found=0
objects=0
for link_file_list in "$@"; do
    test -f "$link_file_list" || { echo "error: missing link file list $link_file_list" >&2; exit 1; }
    while IFS= read -r object || [ -n "$object" ]; do
        [ -n "$object" ] || continue
        if [ ! -r "$object" ]; then
            echo "error: cannot read linked object $(basename "$object"), so its networking imports cannot be checked" >&2
            exit 1
        fi
        objects=$((objects + 1))
        if grep -Eiq "$network_imports" <<< "$(/usr/bin/xcrun nm -u "$object")"; then
            if [ "$(basename "$object")" = "$allowed_object" ]; then
                allowed_found=1
            else
                echo "error: $(basename "$object") imports a networking API; only $allowed_object may" >&2
                exit 1
            fi
        fi
    done < "$link_file_list"
done
[ "$objects" -gt 0 ] || { echo "error: the link file list names no objects" >&2; exit 1; }

# Libraries the app loads from its own bundle, such as the package frameworks Xcode makes for test
# builds, are checked the same way: none may import networking. Each must be found and readable.
frameworks_dirs=("$(dirname "$executable")/Frameworks")
[ -n "${KEEPER_AI_NETWORK_FRAMEWORK_DIRS:-}" ] && IFS=: read -r -a extra_dirs <<< "$KEEPER_AI_NETWORK_FRAMEWORK_DIRS" && frameworks_dirs+=("${extra_dirs[@]}")
while read -r install_name _; do
    case "$install_name" in
        @rpath/*|@executable_path/*|@loader_path/*) ;;
        *) continue ;;
    esac
    relative=${install_name#@*/}
    relative=${relative#Frameworks/}
    library=
    for dir in "${frameworks_dirs[@]}"; do
        if [ -r "$dir/$relative" ]; then library="$dir/$relative"; break; fi
    done
    if [ -z "$library" ]; then
        echo "error: cannot find $(basename "$install_name"), which the app loads, so its networking imports cannot be checked" >&2
        exit 1
    fi
    if grep -Eiq "$network_imports" <<< "$(/usr/bin/xcrun nm -u "$library")"; then
        echo "error: $(basename "$library") imports a networking API; only $allowed_object may" >&2
        exit 1
    fi
done < <(tail -n +2 <<< "$libraries")

if grep -Eiq "$network_imports" <<< "$(/usr/bin/xcrun nm -u "$executable")" && [ "$allowed_found" -eq 0 ]; then
    echo "error: Pendant Keeper imports a networking API that no checked object accounts for" >&2
    exit 1
fi
echo "Pendant Keeper AI networking linkage check passed: networking only from $allowed_object"
