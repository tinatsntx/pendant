#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
binary_dir="$(swift build --show-bin-path)"
modules="$binary_dir/Modules"

cat > "$scratch/ack.swift" <<'SWIFT'
import PendantCore
func cannotAcknowledge(_ token: AckBoundary.Token) {
    _ = CommandPolicy.ack(token, messageIndex: 0, requestID: 1)
}
SWIFT
if swiftc -typecheck -I "$modules" "$scratch/ack.swift" > "$scratch/ack.log" 2>&1; then
    echo 'FAIL: ACK was callable in M0'
    exit 1
fi
if ! grep -q "ACK encoding is compiled out until approved Milestone 4" "$scratch/ack.log"; then
    cat "$scratch/ack.log"
    exit 1
fi

cat > "$scratch/token.swift" <<'SWIFT'
import PendantCore
func cannotForge(_ scope: PageScope) {
    _ = AckBoundary.Token(scope: scope, oldest: 0, upTo: 999)
}
SWIFT
if swiftc -typecheck -I "$modules" "$scratch/token.swift" > "$scratch/token.log" 2>&1; then
    echo 'FAIL: ACK token had a public constructor'
    exit 1
fi
if ! grep -q "inaccessible due to 'fileprivate' protection level" "$scratch/token.log"; then
    cat "$scratch/token.log"
    exit 1
fi
echo 'PASS: ACK is unavailable and token construction is inaccessible to clients'

cat > "$scratch/trial.swift" <<'SWIFT'
import PendantCore
func cannotAccessTrialAuthorization(_ authorization: Archive.AckAuthorization) {}
SWIFT
if swiftc -typecheck -I "$modules" "$scratch/trial.swift" > "$scratch/trial.log" 2>&1; then
    echo 'FAIL: ACK trial authorization was exposed to clients'
    exit 1
fi
if ! grep -q "'AckAuthorization' is inaccessible due to 'internal' protection level" "$scratch/trial.log"; then
    cat "$scratch/trial.log"
    exit 1
fi
echo 'PASS: The one-shot ACK trial authorization is internal'

cat > "$scratch/ack-write.swift" <<'SWIFT'
@testable import PendantCore
func cannotRetainWrite(_ write: consuming Archive.AckWrite) {}
SWIFT
if swiftc -typecheck -I "$modules" "$scratch/ack-write.swift" > "$scratch/ack-write.log" 2>&1; then
    echo 'FAIL: ACK write capability can escape the coordinator'
    exit 1
fi
if ! grep -q "'AckWrite' is not a member type of class 'PendantCore.Archive'" "$scratch/ack-write.log"; then
    cat "$scratch/ack-write.log"
    exit 1
fi
echo 'PASS: No retainable ACK write capability exists'

if [ "$(uname -s)" = Linux ]; then
    ldd "$binary_dir/PendantCorePackageTests.xctest" > "$scratch/link.log"
    if grep -Eiq 'FoundationNetworking|libcurl|libNetwork|Network\.framework' "$scratch/link.log"; then
        cat "$scratch/link.log"
        echo 'FAIL: networking linked into the Linux package tests'
        exit 1
    fi
    echo 'PASS: Linux test binary has no FoundationNetworking/curl/Network linkage'
fi
