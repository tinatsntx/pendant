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
    echo 'FAIL: raw ACK encoder was callable'
    exit 1
fi
if ! grep -q "error:" "$scratch/ack.log"; then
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
cat > "$scratch/valid.swift" <<'SWIFT'
import Foundation
@_spi(KeeperStorageFreeing) import PendantCore
func submit(_ token: AckBoundary.Token, scope: PageScope, connection: UUID, index: UInt32) throws {
    try CommandPolicy.ack(token, scope: scope, connection: connection, index: index) { _ in }
}
SWIFT
swiftc -typecheck -I "$modules" "$scratch/valid.swift"

sed 's/@_spi(KeeperStorageFreeing) import/import/' "$scratch/valid.swift" > "$scratch/ordinary.swift"
if swiftc -typecheck -I "$modules" "$scratch/ordinary.swift" > "$scratch/ordinary.log" 2>&1; then
    echo 'FAIL: the ordinary import used by the Trial target exposes typed ACK'
    exit 1
fi
grep -q 'inaccessible' "$scratch/ordinary.log"

cat > "$scratch/grant.swift" <<'SWIFT'
import Foundation
import PendantCore
let grant = AckBoundary.Grant(connection: UUID(), expires: .now)
SWIFT
if swiftc -typecheck -I "$modules" "$scratch/grant.swift" > "$scratch/grant.log" 2>&1; then
    echo 'FAIL: client can mint radio grants'
    exit 1
fi
grep -q 'inaccessible' "$scratch/grant.log"

echo 'PASS: typed synchronous submission compiles; raw encoding, token construction and grants are inaccessible'
# Check the actual app sources as well as an ordinary client compiled against the module.
swift test --skip-build --filter 'FormatAndSafetyTests.test(ProbeSourcesAreReadOnlyAndOffline|SourcesHaveNoForbiddenCommandsNetworkingOrDependencies)' > "$scratch/app-boundary.log"
grep -q 'Executed 2 tests, with 0 failures' "$scratch/app-boundary.log"
echo 'PASS: Probe and Trial sources cannot import the privileged SPI, reference the encoder, or add a GATT sink'
# Reference tokens can be aliased. Actual consumption, revocation and expiry require runtime checks.
swift test --skip-build --filter PhoneStorageTests.testToken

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
