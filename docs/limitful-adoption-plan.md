# Plan: taking the best of Limitful into Pendant Keeper, plus the website

Draft 1, 2026-12-22. This merges an independent council of three reviewers: Codex GPT-6.3 Astra, Claude Opus 5.6 and Gemini 4 Neon, all at high effort. Each was given the same brief and [the comparison report](limitful-comparison.md). Their claims were re-checked against GitHub `main` at `27ebb16`.

**Owner directive.** Limitful's hardware findings are accepted without re-testing:
- USB `ble unpair` keeps stored recordings.
- Setting the clock on connect fixes dates.
- Speaker ID fails on real Pendant audio.
- The Pendant has no recording-off switch.

The first ordinary real-device use counts as the confirmation. Claude still reviews Bluetooth changes.

## Council at a glance

| Member | Confidence | Main emphasis |
|---|---|---|
| Codex Astra | 9/10 | Reconcile privacy wording with what the app actually does before any new outbound feature |
| Claude Opus 5.6 | 8/10 | Safety first: the 24-hour freeing gap, untrusted dates, setTime |
| Gemini Neon | 8.5/10 | Close the pre-#32 privacy holes (dates, Tailscale, Ollama) first. iCloud isn't in the installed build |

**Unanimous:**
- GitHub Pages becomes the main site, and the ChatGPT Sites address only forwards to it.
- The docs are restructured in Limitful's plain style, in our own words.
- It's too early for a video, so screenshots come first.
- The web viewer runs only in the browser and uploads nothing.
- Phase 5 stays deferred.
- Website and docs work runs alongside the app work, not after 6e.

## Verified corrections to the comparison report

- **The wake diary has mostly shipped.** `AutoSyncScheduler.swift:82` keeps the last 24 background events. Add fields only if an experiment needs them.
- **The backlog / Auto-free path has no age wait.** `authorizeBacklogAck` (`Archive.swift`) checks hashes and the 64-page margin. The 24-hour `minimumAge` applies only to the phone-storage path (`PhoneStoragePolicy.swift:12`). Auto-free (`SyncEngine.swift:2357`) uses the backlog path.
- **The installed build has no iCloud.** The IPA workflow builds the `PendantKeeper` scheme. `KEEPER_ICLOUD` exists only in the separate `PendantKeeper-iCloud` configuration. That rules out the "encrypted bundles through iCloud" option (D) for now. It also means iCloud Drive offload isn't running on the phone.
- **The Python tests need pytest.** `tests/test_archive_verify.py:23` imports it, so converting a single file wouldn't be enough.
- **The web viewer's CSP was too strict.** `default-src 'none'` would block the viewer's own scripts. Use `default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src blob:; connect-src 'none'; form-action 'none'; base-uri 'none'`.
- **No browser storage or PWA yet.** Every project site on `tinatsntx.github.io` shares one origin, so the viewer stores nothing until there's a custom domain.
- **Viewer stage 1 is 2–3 weeks**, not one.
- **There is no `LICENSE` file.** The code is public, but nobody has clear permission to reuse it.
- **Two docs are out of date.** `ios/PendantKeeper/README.md:142` and `:211` still call the #37 fix "planned", and `docs/keeper-real-page-sync.md` still calls freeing "blocked".
- **ChatGPT Sites has a deadline.** OpenAI's help page: Sites is "not available on Free or Go", and for Plus and Pro "Hosting is free through January 31, 2027". It documents no external redirect and no GitHub sync; the only export route is "ask Codex to export it".
- **Meeting hand-off is a separate, deliberate exit.** It is on (`KeeperFeatures.selectedMeeting = true`, PR #74), it is separate from #32, and it refuses anything with Private passages left out (`MeetingHandoff.swift:47`). It isn't a leak, but the privacy table must list it. The same goes for audio sharing and the raw audio kept in the iCloud device backup (`StorageFreeing.swift:221-240`, your deletion-policy decision).

## The plan

There are two lanes that barely share files. S is up to 1 week; M is 1–3 weeks.

### Lane A: app safety (Swift, Claude review on Bluetooth)

| # | Change | Acceptance test | Effort | Needs |
|---|---|---|---|---|
| A1 | **Untrusted dates.** Pages dated before 2020, in the future or without a time show "Date unknown", count as Private, and never qualify for age-based freeing or offload | 1970, future and clock-jump fixtures stay protected; raw bytes unchanged | S–M | — |
| A2 | **Set the clock** once per sync connection, after a valid status reply and before downloads start. Also ban writes to the firmware-update (SMP) and Nordic UART services | Fake radio sees exactly one msg 6 before START, none during cleanup or freeing; the source guard allows only that call | M | Claude Bluetooth review; first real sync confirms |
| A3 | **Make backlog freeing / Auto-free wait and re-check.** Require a verified copy that is at least N hours old, and re-check its contents before freeing | A page verified 23 h ago is refused and one verified 25 h ago passes; a clock change can't shorten the wait; a damaged copy is refused | M | **Decision: N = 24 h, or shorter** (see below) |
| A4 | **"Pendant forgot this iPhone" help.** CBError 14 and the pairing and encryption errors show steps and stop background retries; ordinary timeouts still retry. Write the USB move-to-a-new-phone guide | Simulated errors show the steps; timeouts unchanged | S | First real use confirms the codes |
| A5 | **Pre-cloud hardening.** Treat Tailscale `fd7a:115c:a1e0::/48` as cloud; size Ollama from `num_ctx`, defaulting to 4,096 | Unit tests | S | — |
| A6 | **New-phone duplicate check.** A new iPhone sees the Pendant under a different Bluetooth ID, so check that this doesn't cause duplicate downloads (Claude's inference) | Simulated device-ID change with the same pages adds nothing twice | S–M | Before the "move phones" guide is promoted |

### Lane B: website and docs (no Swift)

| # | Change | Acceptance test | Effort | Needs |
|---|---|---|---|---|
| B1 | **Move the site into the repo.** Ask Codex to export the current ChatGPT Site and review it. Commit it to `site/`, then deploy to GitHub Pages with a path-filtered, SHA-pinned workflow, no analytics and a commit stamp in the footer | It is live at `tinatsntx.github.io/pendant/`; DevTools shows no third-party requests; it works on iPhone and PC | S | **Decision: approve public Pages** |
| B2 | **Switch over before 31 Jan 2027.** Update `README.md:5` and the repo homepage setting; replace the ChatGPT Site with a "We've moved" page and link (redirects aren't documented, so test one) | Old link still reaches the new site | S | B1 |
| B3 | **Explain the software, Limitful-style** (outline below). Add `LICENSE`, `SECURITY.md`, `CHANGELOG.md` by build number, and `ROADMAP.md` with "Dropped, with reasons". Add an issue form that warns against pasting transcripts, keys or local paths. Fix the stale #37 and freeing notes. Amend the parity plan's web "Won't" and the Phase 5 exit bar | Every old README section has one new home; every privacy claim traces to a build switch or test | S–M | **Decision: licence** |
| B4 | **Python CI** for the root tools, with pytest pinned as a test-only dependency | A deliberately broken "never DELETE" guard fails CI | S | **Decision: allow pytest for tests** |
| B5 | **Made-up demo data.** Two fictional days, one with a Private stretch, as static files in `site/demo/` | No real data, voices or Limitless branding | S–M | — |
| B6 | **Web viewer, stage 1** (`site/lifelog/`). Opens an `api_export.py` folder on a PC and checks it against the manifest. It shows days and conversation cards, a speech strip, a calendar, search with context, and click-to-play. It is read-only and stores and uploads nothing. Demo mode uses B5 | Zero requests after load; altered files flagged; imported text can't run as HTML; Ogg plays in your browsers | M (2–3 wks) | — |

### After both lanes: app features, in this order

| # | Change | Effort |
|---|---|---|
| C1 | Ask can read non-dismissed, non-Private to-dos and cite their sources, plus tighter prompt wording | S + M |
| C2 | Speaker labels survive re-transcription (needed before 6e) | S–M |
| C3 | "Pause" button: a Private stretch until you resume, which says plainly that the Pendant keeps recording | M |
| C4 | **6b / #32** when you reopen export, with **"Export for Keeper Web"** as one of its approved exits (Private always left out). The viewer can then show new Pendant recordings, not just old Limitless history | M |
| C5 | 6c (phone mic), 6d (retention), 6e (translation and summary language), in the existing order | as planned |

**Later or only if needed:**
- Search by meaning, but only after a small benchmark shows it beats keyword search.
- Simulator demo archive and automatic screenshots. These are blocked on issue #46, because the Xcode test target doesn't compile.
- An official Limitless export reader, but only once you have a real export zip.
- A read-only Web Serial console.
- A local MCP server.
- EventKit calendar.

**Won't:**
- iPhone serving pages over Wi-Fi, or a hosted backend with your data.
- ChatGPT or Claude web connectors.
- Bluetooth unpair or LED commands.
- Cloud transcription.
- Analytics.
- iCloud relay, while the installed build has no iCloud.

## Hosting answer

**GitHub Pages as the one real site; ChatGPT Sites only as a "we've moved" page.**
- **Cost.** Pages is free for a public repo. ChatGPT Sites needs Plus or Pro, and its free hosting ends 31 Jan 2027 with no stated price after that.
- **Review.** Pages builds from the repo, so the site is reviewed like the code and can't drift from the privacy claims. A ChatGPT Site lives outside the repo.
- **Strict rules.** The viewer needs a strict CSP and has to match each app version.

Limitful does exactly this: Pages from `site/`, at limitful.ai. Grok Build (grok.me) isn't worth adding. A custom domain can wait.

## Explaining the software (Limitful's structure, our words)

**`README.md`, short:**
1. What it is, with a screenshot
2. What it does
3. **What leaves your iPhone**
4. Install and update
5. Status: works / not yet verified
6. More, credits, "not affiliated with Limitless"

The export-tool manual moves to `docs/export-tools.md`.

**The "What leaves your iPhone" table** has these columns: feature, default, what's sent, where, what triggers it, and whether Private is honoured. It needs these rows, so that "never leaves the phone" is true as written:
- AI providers (off until #32 / Gate 3c)
- confirmed meeting hand-off (on; refuses Private)
- audio share
- Files export
- iCloud device backup (raw audio and AI chats included, by your choice)
- Apple speech-model download

**New docs:**
- `docs/guide.md`, everyday use: Today, Ask, Reminders, Recordings, Private and Pause, languages, sync, troubleshooting. Taken out of the 9,000-word Keeper README.
- `docs/pendant.md`: buttons and lights, about 38 h capacity, no off switch, clock, moving to a new phone over USB. The USB guide says "reported by Limitful on firmware 1.1.20", "sync first" and "type only `ble unpair`".
- `docs/experiments.md`: question, method, result, decision, including negative results, with Limitful credited for its measurements.

**`ios/PendantKeeper/README.md`** keeps the build, CI, diagnostics and recovery internals.

**Site pages:** Home · Install · Privacy · Moving from Limitless · Demo · Lifelog viewer.

**Never copy:** Limitless's logo or product photo, Limitful's prose, demo conversations or voices. Copied code needs an `ios/NOTICE` entry.

## Video

**Too early, by unanimous agreement.** Start with 4–6 screenshots and 2–3 short silent clips (find a moment → play it; mark a day Private; open an Ask citation), made from the demo data.

**Make the video once all of these are true:**
- 6b has shipped.
- A second phone has paired.
- The main screens are unchanged across two releases, or about four weeks.
- One CI job can regenerate every screenshot (after #46).

**The cheapest safe way:**
- Use a UI test in the simulator, recorded with `simctl`, with captions added separately. A redesign then means re-running the test, not re-shooting.
- Use fictional data, synthetic voices or none, Keeper's own artwork, and a "made-up conversations" label.

## Decisions for Tina

1. **Auto-free wait.** Wait 24 h after a verified copy (Claude, Codex), or keep a shorter wait so a nearly full Pendant (about 38 h) isn't stuck (Gemini)? *Recommended: 24 h, with Keeper warning you when the Pendant is above about 80% full.*
2. **GitHub Pages public, with ChatGPT Sites as a "moved" page before 31 Jan?** *Recommended: yes.*
3. **Licence.** *Recommended: MIT, the same as Limitful and Omi, if you want others to reuse the code.*
4. **Replace web "Won't" in the parity plan** with "read-only, browser-only viewer and public site"? *Recommended: yes.*
5. **pytest as a test-only dependency?** *Recommended: yes.*
6. **Include "Export for Keeper Web" when #32 reopens?** *Recommended: yes, with Private always left out.*
7. **Do you have an official Limitless export zip?** *Recommended: check; no reader until there's one.*
8. **Pause-as-Private button?** *Recommended: yes.*
9. **Phase 5 exit bar.** It must beat "always guess the main speaker" on real recordings you labelled. *Recommended: yes, and stay deferred.*
