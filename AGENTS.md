# Agent instructions

These notes apply to Codex, Claude Code, T3 Code, and other coding agents working in this repository.

## iOS / Xcode Testing (Do NOT use GitHub Actions)
- Never run or trigger GitHub Actions macOS workflows (such as `keeper-ipa.yml` or `transcripts-macos.yml`) or add `push`/`pull_request` triggers to `macos-*` jobs — GitHub bills macOS runner minutes at 10x on private repos.
- To run Xcode builds or iOS Simulator tests, push your branch, open or update a pull request, and comment on the PR:
  `gh pr comment <PR_NUMBER> --body "/test-ios"`
  (Optionally include a scheme or test filter, e.g. `/test-ios scheme=Keeper`.)
- Casey will run the Xcode build and Simulator tests on the Grok Build macOS cloud computer and post the pass/fail summary (with compiler errors or failing test lines) back as a comment on the PR. Check results with `gh pr view <PR_NUMBER> --comments` and iterate from there.
- Scope boundary: the cloud Mac runs Xcode builds and iOS Simulator tests only — not physical Bluetooth/Pendant hardware tests or App Store uploads.
