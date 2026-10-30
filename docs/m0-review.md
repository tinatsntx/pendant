# M0: PendantCore review packet

Local review candidate prepared October 30, 2026 from main `8d60596` on
`ios/m0-core`. This text is also the proposed pull request description. Branch
publication and PR creation await Tina's access decision in the plan's section 9.
Nothing is merged, and no later milestone is implemented.

## Result

Adds a dependency-free Swift 6 library under `ios/PendantCore`: bounded protobuf
parsing and fragment reassembly, an allowlisted command encoder, raw-page archival,
an append-only durable ledger, a contiguous verified boundary, and an Ogg Opus
muxer. ACK byte encoding is absent and its public entrypoint is compile-time
unavailable. There is no app, Bluetooth transport or network client.

Raw capture is written and synced before parsing. Files are never replaced by a
replay. Boundary evaluation rechecks the ledger and both raw copies and stops at
the first missing, unsafe or unverified page. Storage errors halt the writer;
conflicting replays are retained in quarantine and block reopening as well.

## Protocol decisions for Claude to review

1. The two pinned codebases disagree on audio subfields. Omi's golden byte-pattern
   fixtures still yield their expected salvaged frame vectors, but they cannot
   advance the boundary. A strict, explicit single-packet field 4/5 schema is used
   for synthetic structural eligibility. **No libopus decode is claimed.** Resolve
   real framing and decoder validation before any M4 ACK implementation.
2. The malformed trailing-wrapper fixture is rejected by the production transport
   parser; its recoverable inner vector is tested independently. This deliberately
   tightens upstream's permissive prefix handling.
3. Storage status has two source layouts; parsing supports both without feeding
   either into an archive automatically. Caller-supplied scope and oldest/newest
   observations must be established in the approved later device work.
4. Wrap behavior is unverified. A decreasing range cannot produce a token. Fresh
   epochs have separate ledger and raw paths, and no records carry over implicitly.
5. Ogg uses a 48 kHz granule clock for 16 kHz mono, 20 ms packets. Encoder delay is
   unverified, so pre-skip is zero and sample-accurate original timing is not claimed.
6. A backup is required for boundary advancement and must be independently readable.
   The code cannot establish that configured paths are different physical drives.
7. A process crash or storage failure leaves an exclusive `.writer-lock` directory
   (even on close, including when full disk prevents writing conflict evidence). Restart fails
   closed until an operator has inspected the archive and stale lock. Truncated
   ledgers are preserved and rejected, never silently repaired.

## Validation

- Swift 6.0.3 on Linux, official container pinned by digest; test container network
  disabled. `swift test`: **24 passed, 0 failed**. The 10,000-page reverse-order run
  stopped at page 5,012 while page 5,013 was missing, then reached 9,999 only after
  the gap was preserved and verified. No ACK bytes can be produced.
- Negative compiler checks: calling ACK and constructing a token both fail for the
  expected safety reasons. Linux linkage audit excludes FoundationNetworking,
  curl and Network. No third-party package dependencies.
- All **12** copied fixture files match the exact upstream Git blob hashes listed
  in `Tests/PendantCoreTests/Fixtures/SOURCES.json`; MIT notices are in `ios/NOTICE`.
- Existing Python exporter/verifier suite: **23 passed, 0 failed**. These tests use
  synthetic data and a local fake server; no account was accessed by the tests.
- Synthetic Ogg round trip through `archive_verify.py scan --python-crc` and ffmpeg:
  **PASS**, one generated-silence file, 50 packets / 1 second, zero integrity or
  decode errors. Reports and generated media remain outside the repository.
- `.github/workflows/pendant-core.yml` runs the Swift tests and negative API/linkage
  checks on a Linux runner for a PR. **GitHub CI has not run.**

Fault injection covers disk-full errors, denied file access, missing/corrupt backup,
raw-file damage, ledger damage, interruptions after primary/backup writes and
ledger synchronization, a partial ledger line, and raw-before-ledger replay.
These are simulated IO failures and recovery tests, not physical power-loss tests.

## Section 7 safety checklist — every item answered

- [x] No destructive device opcode/command is representable by `CommandPolicy`.
  The requested source scan passes; no destructive encoder or generic command API
  is exposed.
- [x] ACK accepts only a boundary token at the API level and is **compiled out in
  M0**. Its byte encoder does not exist. Negative client compilation is checked.
- [x] Raw StorageBuffer bytes are archived and verified before decode-dependent
  work or ledger commitment; malformed/empty/unknown pages remain on disk.
- [x] No networking APIs, model downloads, analytics or crash SDK. Source audit,
  dependency inspection and Linux linkage audit pass. An iOS app linkage audit is
  **not applicable to M0** and remains required when an app target exists.
- [x] **No new runtime dependencies.** Pinned source and fixture MIT notices are in
  `ios/NOTICE`; no dependency approval is needed for this package.
- [x] Only synthetic byte-pattern fixtures and generated silence. No real audio,
  personal transcripts, account exports or verification reports are added.
- [x] Protocol details cite the two pinned revisions and file lines. Disagreements
  and unsupported assumptions are marked `UNVERIFIED` and covered by fail-safe
  behavior/tests described above. Ogg and SHA-256 also cite their format standards.
- [x] The iOS file-protection branch uses `completeUnlessOpen`. Linux injected
  full-disk/denied-access tests pass. **Native Apple compilation and locked-phone
  protection behavior are unverified**, and must be checked on the Mac/iPhone in
  the later authorized milestone; they are not claimed as executed here.
- [x] Neither code nor CI asks Codex to contact hardware. No device, signing,
  firmware, account or settings action is part of M0. Tina's separately requested
  Limitless export download task is outside the implementation and its tests.

Claude's review is required before this branch merges. No M1 signing, device
probing, transition, ACK enablement or paid infrastructure action is authorized by
this packet.
