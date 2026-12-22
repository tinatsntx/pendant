# Limitful vs Pendant Keeper: what to take, what to skip

*Compared against Limitful at commit 56c4617 (MIT), read-only. Every finding below went through a second check. Findings that check corrected appear in their corrected form. Items the checkers added themselves were not checked again and are marked "(added in review)".*

## 1. Bottom line

- **What Limitful is.** A Python desktop app for Mac and PC. It syncs the Pendant over Bluetooth or USB, transcribes with Whisper, and shows a local web "Lifelog" at localhost. It has Claude or Ollama summaries and Ask, an MCP server, Google Calendar, and an experimental phone app that only passes recordings on to the computer. It has run daily on one real Pendant with firmware 1.1.20.
- **Where Limitful is ahead:**
  - It knows hardware facts we don't. The biggest is that a USB command lets a new device pair without a factory reset.
  - It has honest measurements, many of them negative. Speaker labelling fails on real Pendant audio, and search by meaning beats keyword search.
  - It has search by meaning, a calendar link, a delete-a-stretch feature, a web Lifelog, and public-facing basics: a website kept in its repo, a privacy table, SECURITY.md and a changelog.
- **Where Keeper is ahead.** Freeing Pendant storage safely, protocol strictness, crash safety, privacy enforcement, quote-checked citations, to-do quality, cost controls and background sync. Limitful can free Pendant pages it never received and never checks the result. Don't move toward its model.
- **A correction to our own records.** Keeper already ships real-Pendant backlog freeing (commit bdcef50, 10 Dec). It works in chunks and reads the Pendant's status after every free. `docs/keeper-real-page-sync.md` still says freeing is "blocked".
- **Most worth taking:**
  1. A USB route to move the Pendant to a new phone without erasing it (hardware test first).
  2. A persistent wake diary, so we can finally measure background sync.
  3. Clear "the Pendant forgot this iPhone" guidance.
  4. Ask that can see the to-do list.
  5. A static, browser-only web viewer plus a website kept in the repo.
- **A newly found risk.** Keeper never sets the Pendant's clock, and Limitful sets it on every connect. If the Pendant reboots after its battery runs flat, its recordings may carry bogus dates and fall outside Private marks. Test this soon.

## 2. Ranked adoption list

| # | What | Why it matters | Effort | Where it lands in Keeper | Decision needed? |
|---|---|---|---|---|---|
| 1 | **Wake diary**: a capped on-phone log of each automatic wake (what triggered it, foreground or background, locked or not, time left, result), with no transcript text | Today wake triggers live only in memory. Without this we can't measure locked or background sync or any wake experiment | S | `SyncEngine.swift` and `AutoSyncScheduler.swift`, shown in Archive › Diagnostics | No |
| 2 | **"Pendant forgot this iPhone" message**: give CBError 14 and the ATT insufficient-encryption and insufficient-authentication errors their own plain-English steps (Forget This Device, toggle Bluetooth, the USB note), and stop retrying in the background | All of these currently fold into one generic "problem" with backoff (`KeeperRuntime.swift:55-76`) | S | `KeeperRuntime.swift`, the setup text in `SyncEngine.swift:2387` | No (exact codes confirmed on hardware) |
| 3 | **"What leaves your iPhone" table** in the README and on the website | Keeper's enforcement is strong but its explanation is scattered. One table, backed by the network-linkage checks | S | `README.md`, `ios/PendantKeeper/README.md` | No |
| 4 | **Website source in the repo with GitHub Pages**: path-filtered, actions pinned by SHA, no analytics | The site gets reviewed like the code and can't drift from the privacy claims | S | new `site/` and `.github/workflows/` | Yes (public publishing) |
| 5 | **Ask reads the to-do list**: add non-dismissed to-dos (state, due date, source quote) as citable items for "what did I agree to" questions. Citations resolve to the source passage, so quote checking still works | Starter questions like "What did I agree to this week?" are answered from keyword hits alone today. Must filter dismissed items explicitly, since they keep their text. Cap the count, because Apple's model has about 4K tokens | M | `AskEngine.swift`, `Retrieval.swift` | No |
| 6 | **Paraphrase benchmark, then search by meaning on device**: Apple NaturalLanguage embeddings, each passage embedded with its neighbours from the same recording. Show these hits as a separate labelled "Related moments" list and never count them as "something matched" | Limitful measured keyword search at 0/2/3 against meaning search at 8/9/14. Keeper's AI phase 5 already plans this, but it plans to "merge by rank", and Limitful showed the scores can't support that | S, then L | `PassageIndex.swift`, `keeper-ai-design.md` phase 5 | Yes (if NLContextualEmbedding needs Apple asset downloads) |
| 7 | **Static "Keeper Web" viewer, stage 1**: a browser-only page that opens an api_export.py folder on the PC, checks sha256, and has a day page, a speech strip, a shaded calendar, quick find, search results with context, and click-to-play. Strict CSP (`default-src 'none'; form-action 'none'`) | The web aspect without touching #32 or Private | M (stage 1) | `site/lifelog/` | Yes (amend the parity plan's web "Won't") |
| 8 | **Demo archive**: fictional days, one marked Private, simulator-only and kept apart from the real archive. It feeds UI-test screenshots and a public web demo | A safe web demo, safe bug reports, and screenshots that never use real data | L | new launch argument plus an XCUITest job on the macos-26 runner | No |
| 9 | **Official Limitless export reader**: Markdown lifelogs, one Ogg per recording named in local time, reminders JSON, time zone worked out from the data | Keeper reads only the api_export.py layout. An official export would import zero days. **Get a real export first**: our docs and Limitful disagree on the format | M | `PendantHistory`, `archive_verify.py`, the web viewer | Yes (do you have one?) |
| 10 | **"Pause" as Private**: a Private span that runs from now until Resume, applied by page time. Audio is still kept; the text never leaves the phone. The UI says the Pendant keeps recording, and that holding the button 2 s turns it off | The Pendant has no recording-off control. This covers consent mode (parity row 50) without deleting anything | M | `PrivateMarks.swift` | No |
| 11 | **Prompt wording, in our own words**: a note that the text may contain speech-recognition errors, leave out numbers that look misheard, "Today is <date>" in Ask, write outcomes rather than activities, skip meeting chatter | Cheap quality gain. Don't try to merge one subject across recap chunks, because each recap item needs a single quote that can be checked | S | `AskEngine.swift`, `TodoExtraction.swift`, `RecapEngine.swift` (bump prompt versions) | No |
| 12 | **Speaker labels survive re-transcription** (added in review): when a transcript is replaced, carry labels over by time overlap, or tell the owner they were dropped | Labels are keyed by a hash of the words, so the Phase 1 language override will silently lose them | S–M | `SpeakerLabels.swift` | No |
| 13 | **SECURITY.md, issue form, build-numbered CHANGELOG, ROADMAP with "dropped, with reasons"**. The issue form asks for build, commit and firmware, and warns against pasting transcripts, keys or local paths | A public repo with none of these | S | repo root, `.github/ISSUE_TEMPLATE/` | No |
| 14 | **Run the root Python tests in CI** | The api_export "never calls DELETE" guard isn't run by CI. Note that `tests/test_ack_trial_policy.py` is pytest-style, so `unittest discover` would skip it silently. Convert it to unittest rather than adding pytest | S | `.github/workflows/` | No (yes if adding pytest) |
| 15 | **Web Serial Pendant console** (Chrome or Edge on a computer): read-only commands only (`dev ver`, `battery info`, `storage status`). `ble unpair` comes later, behind a typed confirmation and a before-and-after page count | Fills in the firmware version (parity row 53), helps settle the 77% vs 100% battery question, and makes the unpair route easy | M | `site/` (companion page, not the app) | Yes (for the unpair button) |

Worth doing later (all lower value):
- Name a speaker once per imported conversation, after checking what the API's `speakerName` really contains.
- Now Playing controls on the lock screen, and playback that runs across a conversation's recordings. This needs the `audio` background mode, which Keeper doesn't have.
- Calendar via EventKit, opt-in (a decision for you).
- Owner can rename a conversation (parity row 23).
- Quiet hours for the "hasn't synced" reminder.
- Clear AI keys after a fresh install (low value: feature opt-ins already reset when the app is deleted).
- "Add audio file", alongside 6c.
- Seed recognition hints from the 6e dictionary.
- Tolerate range-style citations such as `[1-3 "..."]`.
- A local stdio MCP companion over a folder on the PC.

## 3. Hardware and experiment lessons

1. **A new host can pair without a factory reset.** On firmware 1.1.20, typing `ble unpair` into the Pendant's USB shell made it forget its paired devices, and its 1,400 stored pages survived. The parity plan (line 59) assumes a factory reset is needed, which may wipe unsynced recordings.
   - **Your hardware check:** do a full Keeper sync and note the stored page count. Plug the Pendant into a computer and open a serial terminal at 115200. Type *only* `ble unpair` (the shell also offers erase commands) and wait for "Unpaired BLE devices". On the old iPhone, use Forget This Device; on the new one, toggle Bluetooth and open Keeper. Write down whether iOS shows a pairing prompt and which error appears first, then compare page counts. A host that had never seen the Pendant was not tested.
2. **Keeper never sets the Pendant's clock** (setTime is on its refused list). Limitful sets it on every connect, and it rebuilds the time of pages recorded before the clock was set from the Pendant's uptime. Keeper uses the raw timestamp (`RecordingGroups.swift:55-57`). With the Limitless app gone, nothing resets the clock after a flat-battery reboot. Recordings could land in 1970: on the wrong day, and **outside a day's Private mark**.
   - **Your hardware check:** let the Pendant run flat, charge it, record before Keeper connects, then sync and look at the dates.
   - **Until then:** treat any recording dated before 2020 as Private and "date unknown". Check that the offload and freeing age rules never trust such dates.
3. **The firmware has no way to stop recording.** It pauses during silence (`vad_threshold_ms` 5000), and live-stream mode keeps writing to storage (15 pages in 20 s, measured). Capacity is 95,232 pages × about 1.45 s, roughly 38 hours, which matches our own count. Update parity row 3: mute and stop can't be shown because they don't exist. We can show "about N hours of room left".
4. **The Pendant also exposes firmware-update (SMP) and Nordic UART services** over Bluetooth. Add both UUIDs to the forbidden-source test so nothing ever writes to them without approval. Our status field 5.3.1 = 5000 may be the same silence setting. That is unproven, so check it with the USB console.
5. **Speaker ID doesn't work on Pendant audio**, by Limitful's measurement:
   - Always guessing the main speaker scored 63%. The best local method scored 62%; methods that had to guess the number of speakers scored 28–49%.
   - Claude reading the text scored 58%, and Deepgram 44% against a 57% baseline.
   - The same tools split a clean test file correctly, so Phase 5's synthetic-voice exit criterion would pass a method that fails on real recordings.
   - Loudness doesn't identify the wearer either.
   - **Action:** keep Phase 5 deferred. Rewrite the exit bar as "clearly beats always-guess-the-main-speaker on real recordings, scored against passages *you* labelled in Keeper". Limitless labels are inconsistent in 43% of conversations, so use them only as a second check. The margin to require is still to be set.
6. **Whisper invents phrases on silence.** Keeper has never tested Apple's recognizer on silent Pendant audio.
   - **Your device check:** transcribe a batch of real recordings with nobody speaking and count passages that appear.
   - Add a confidence or duration floor only if something shows up. Whisper's threshold doesn't carry over to Apple's recognizer.
7. **Battery-level notifications as a background wake** (unmeasured). This is a possible route to faster sync. Run it as a logged one-day experiment using the wake diary. It also has to fit Keeper's rule that the radio link stays quiet during syncs and storage work.
8. **The Ollama context window.** Keeper assumes 8,192 tokens for a model on your Mac. Ollama's OpenAI-style endpoint can't raise its context window, and when a prompt overflows, Ollama silently cuts the *start*, which is where the injection guard sits. Size the model from `/api/show`'s num_ctx, or else assume 4,096. This can't affect anything yet, because #32 keeps transcript text away from the Mac, but fix it before that gate opens.
9. **A Tailscale gap at the home/cloud boundary** (`HostLocality.swift:48-58`). A Mac reached at its Tailscale IPv6 address counts as "home", while the same Mac at its 100.x address counts as "cloud". Add an explicit cloud rule for `fd7a:115c:a1e0::/48`, with a test.
10. **Backlog freeing skips the 24-hour wait** (added in review). The path that ships needs only a local copy and a 64-page margin. Your chosen policy says phone plus iCloud backup with a 24-hour delay. See decision 3.
11. **Smaller lessons:**
    - Limitless export timestamps run about 1 s late.
    - Chasing filler words ("mhm", "uh") isn't worth it.
    - Small models write range citations, which Keeper drops. That fails safe.

## 4. Where Keeper is already better (don't regress)

- **Freeing Pendant storage.**
  - Limitful frees every 25 pages mid-download, counts from the first page it *received* rather than the oldest stored page, can free pages it never got, frees by default, and never reads status again afterwards.
  - Keeper gates each free with a single-use token tied to one connection, counts from the oldest stored page, and frees in chunks: a 32-page probe, then up to 256, reading status after every free.
- **Protocol strictness.**
  - Keeper rejects bad or out-of-range fragments, matches each status reply to its request, works out the open newest page, and reconnects only to the saved Pendant.
  - Limitful can glue missing fragments together as empty bytes, scans any notification for a status reply, waits out a 30 s stall on every sync, and connects to the strongest nearby "pendant".
- **Background sync.** Keeper uses real state restoration, BGAppRefresh and charging BGProcessing, auto-reconnect, and handles a locked phone. Limitful's phone app has no background tasks, a no-op restore handler, and a fake audio mode.
- **Transcripts.** Keeper has per-word timing in passages of about 2 s, overlap stitching, and a fixed language per recording. Limitful has segment-level lines and per-file language auto-detect.
- **Exact search.** Keeper uses FTS5/bm25 with accent folding and phrases that can span segments. Limitful does a LIKE scan over the table. One small borrow: prefix search (`lease*`) to catch plurals.
- **Store safety.** Keeper's #37 fault-tested atomic writes and single-transaction migrations, against Limitful's separate ALTER statements, Markdown writes that aren't atomic, and no crash tests.
- **Conversation splitting.** Keeper's is pure, splits at Private boundaries, and regenerates cards by fingerprint. Limitful's is append-only.
- **Import safety.** Keeper's import is hash-checked and size-capped, and imported text stays on the phone. Limitful's import has no caps or checksums and mixes imported lines into the transcripts it sends to Claude.
- **Ask citations.** Keeper keeps a citation only if it was sent and its quote is found in the passage. Limitful links any line id that exists.
- **To-dos.** Keeper requires an exact quote, applies its own filters and due-date parsing, and dedupes. Limitful uses a line number only and skips any conversation that already has a reminder.
- **Cost and privacy controls.** A per-feature router, locality computed from the host, budget reservations and an activity log with no text in it. Limitful has none of these.
- **CI supply chain.** Actions are pinned by SHA and containers by digest, and the network-linkage checks fail the build if networking leaks.

## 5. Skipped

- **Bluetooth unpair command (msg 15) and LED brightness (msg 26).** An empty msg 15 means *wipe*, and it was tested only on a simulated Pendant. Dimming the LED weakens the consent signal. Both widen the write allowlist.
- **Hosted transcription (Deepgram).** It sends raw audio to the cloud and breaks Private. It also measured no better than guessing.
- **Google OAuth or .ics calendar links.** They break rule 4. EventKit on the phone covers the same need.
- **An Ask that runs tools in a loop for up to 14 turns.** Far more text leaves the phone, the cost multiplies, and it raises prompt-injection risk. v1 models get no tools.
- **Phone access over the LAN** (plain HTTP and a passcode). It breaks Private and #32, and has real flaws: a cookie without the Secure flag, a lockout anyone can trigger, and remote sessions that can change settings, swap the AI provider and delete.
- **Phone-to-computer page relay.** Keeper is the primary store.
- **"Sync as you talk" (live-stream mode left on).** Keeper reads that mode as "downloads on", which would trigger recovery and lock freeing.
- **Mid-download freeing and freeing by default.**
- **Plausible analytics on the site.** It's a third-party script that runs against the privacy message.

## 6. The web aspect

**Hosting: use GitHub Pages, deployed from `site/` in this repo** by a path-filtered workflow. It's free for a public repo, every change goes through a reviewed PR like the app, and it can carry a strict CSP. On the other hosts:

- **Grok Build (grok.me) does host sites now.** But it's built by chat rather than from a reviewed repo, its free-tier publishing and what happens when a subscription lapses are unclear, and it reportedly defaults to "anyone with the link".
- **Groq** is an AI service, not a host.
- **chatgpt.site** (the current host) is paid-only, in beta, and its source isn't in the repo.

Keep chatgpt.site, or grok.me if wanted, only as a redirect or mirror.

The options considered:

| Option | What it is | Verdict |
|---|---|---|
| **A** | Public site with a demo Lifelog filled with made-up data | Do now |
| **B** | Static browser-only viewer: opens a folder on the PC and uploads nothing | Do now (stage 1) |
| **C** | iPhone serves its Lifelog over the LAN | Rejected: breaks #32 and only runs while Keeper is open |
| **D** | Encrypted bundles through iCloud | Later, as an optional source for B |
| **E** | Hosted backend holding the data | Rejected: puts private recordings on a third party |

**Plan:**
- **Phase 1, about a week, with no Swift changes:**
  - Landing page, install guide, privacy table and "Moving from Limitless" checklist.
  - Viewer stage 1 over api_export.py output, plus a demo mode.
  - Exit criteria: DevTools shows no outbound requests, nothing third-party loads on the origin, and the parity plan (lines 20 and 129) is amended with a scoped web row.
- **Phase 2:** the official-export reader, once we've seen a real export.
- **Phase 3 (blocked on #32):** an "Export for Keeper Web" bundle with Private removed at the source check.
- **Phase 4 (optional):** a local stdio MCP server on the PC.

**ChatGPT and claude.ai connectors** need an internet-reachable server, so mark them Won't. Also note that over MCP, Keeper's quote-checked citations can't be enforced, because the client's model writes the answer.

## 7. Decisions for Tina

1. **Run the USB `ble unpair` test on your Pendant** (full sync first, page counts compared)? *Recommended: yes, soon.*
2. **Clock test, then setTime?** Run the flat-battery clock test. If dates come back wrong, allow Keeper to send setTime once per connect (it deletes nothing), after Claude's Bluetooth review. *Recommended: test first. Add the defensive "pre-2020 = Private" rule now either way.*
3. **Backlog freeing and the 24-hour backup wait.** Should backlog freeing also wait for the 24-hour backup, as your policy says, or is a phone copy enough for this path? *Recommended: add the 24-hour wait.*
4. **Host:** GitHub Pages from the repo, with chatgpt.site redirecting to it and no grok.me? *Recommended: yes.*
5. **Make the website public on Pages, and replace web "Won't" in the parity plan with a scoped, read-only, browser-only web row?** *Recommended: yes.*
6. **Do you have an official Limitless export zip, or only api_export.py output?** *Recommended: check before any reader is built.*
7. **Change the Phase 5 Speaker ID exit criterion** to "beats always-guess-the-main-speaker on real recordings you labelled"? *Recommended: yes. Keep Phase 5 deferred.*
8. **Add a "Pause" button that marks time as Private** (nothing is deleted)? *Recommended: yes.*
9. **Web Serial console:** *Recommended: read-only first. Add the unpair button only after decision 1's test passes.*
10. **Use your iPhone calendar (EventKit, opt-in, on-device) to spell names and recognise meetings?** It's a new permission. *Recommended: not now. Revisit after 6e.*
11. **Let SpeakerBook names bias speech recognition?** *Recommended: no for now. Use only the 6e word dictionary.*
12. **Demo dataset, plus a public web demo built from it?** *Recommended: yes.*
13. **Local MCP companion for Claude Desktop?** *Recommended: defer until Phase 1 of the web plan ships.*
14. **Confirm that phone-as-server (C) and hosted backend (E) are Won't.** *Recommended: confirm.*
15. **Check that iCloud Drive offload handles Private-marked recordings the way you expect.** The review couldn't confirm either way. *Recommended: check before option D is considered.*
16. **Python CI:** convert the one pytest-style test file to plain unittest, rather than adding pytest as a dependency? *Recommended: convert.*

## 8. Licence note

Limitful is MIT-licensed. Ideas, measurements, format facts and hardware observations are free to use, and nearly everything above is idea-only. If we copy any actual code, prompt text, website prose, test vectors (`mobile/test/vectors.json`) or near-verbatim workflow YAML, it needs an attribution entry in `ios/NOTICE` naming limitful@56c4617 and the MIT licence. That applies to the Web Serial regexes and wait-for-the-boot-log logic, `scoring.py`, `locate_lines`, `mcp_server.py` and `index.html`. Re-implementing the logic in our own words needs no entry. Don't reuse Limitful's demo conversations, voices or Limitless branding.

---

# Appendix: web aspect, full design


### What "Grok host it" most likely means
- **xAI Grok Build** is the probable meaning, and it does host sites now. xAI's post of 19 Aug 2026 says Build is "available on every plan" and that "every app you publish gets its own address on grok.me". Custom domains are supported, and visibility can be set to only you, anyone with the link, or public ([grok.com/news](https://grok.com/news/grok-build-for-everyone)). Some things are still unclear: whether the free tier includes publishing (B12 says Build starts on the $8 Plus plan), what uptime xAI commits to, and what happens to a site if the subscription lapses ([B12](https://www.b12.io/resource-center/ai-how-to-guides/how-to-build-a-website-with-grok/), [Datastudios](https://www.datastudios.org/post/grok-build-free-access-app-creation-publishing-models-and-current-limits)). The site is built by chat rather than from a reviewed repo, and the publish screen reportedly starts on "anyone with the link".
- **Groq** is an AI inference API, not a web host, so it doesn't apply here ([FreeTier Atlas](https://freetier-atlas.pages.dev/en/tools/groq/)).
- **"Sites"** probably means ChatGPT Sites, the current host at chatgpt.site (README.md:5). It is paid plans only (not Free or Go) and in public beta. Its source isn't in the repo ([OpenAI help](https://help.openai.com/en/articles/20001339-creating-and-using-chatgpt-sites)).
- **GitHub Pages** is free for public repos, deploys from CI in the repo, and lets us set headers through a `<meta>` CSP. Cloudflare Pages, Netlify and Vercel are also free and allow real response headers. ([Appwrite comparison](https://appwrite.io/blog/post/best-free-static-website-hosting))
- **Recommendation:** use GitHub Pages, deployed from `site/` in this repo. That follows the adopt finding `marketing-site-in-repo-with-pages-ci` (Limitful `site/build.sh:1-16` and `.github/workflows/site.yml`). The site then goes through reviewed PRs like the app code. Keep chatgpt.site or grok.me only as a mirror or redirect if the owner wants one.

### The architectures
| | What it is | Privacy | Swift work | Effort |
|---|---|---|---|---|
| **A** Public site with a demo Lifelog | Marketing, install guide, and a Lifelog filled with made-up data | Nothing personal is online | None | S |
| **B** Static "Keeper Web" viewer, no data on the server | Reads a folder the user picks (`<input webkitdirectory>`; the File System Access API works in Chromium only) and keeps an optional IndexedDB cache. `default-src 'none'; form-action 'none'` | Nothing is uploaded. The only risk is what the user puts in the folder | Stage 1: none (reads api_export.py output on the PC). Stage 2: a #32-gated "Export for Keeper Web" bundle with Private left out at `SourceCheck` | M for stage 1, L with the export |
| **C** iPhone serves its Lifelog over the LAN | `NWListener` plus Bonjour, a pairing code, TLS with a pinned self-signed certificate, read-only | Data leaves the phone on every view, which breaks #32. It only runs while Keeper is in the foreground (UIBackgroundModes at Info.plist:15-20 has no server mode). Limitful's weaknesses show what can go wrong (`lan-phone-access-model`: plain HTTP, global lockout, remote settings changes) | Large: a listener, certificate and pairing UI, plus a new `NSBonjourServices` entry | L. Not recommended |
| **D** End-to-end encrypted relay through iCloud Drive or CloudKit | Keeper writes encrypted bundles into the iCloud Documents container it already uses (ICloudRecordingStore.swift:23). The browser gets the file through iCloud.com or the iCloud for Windows client and decrypts it with WebCrypto, using a key passed by QR code | Ciphertext only. It is still an off-phone export, so it is #32-gated and Private stays out. Key loss means data loss | CryptoKit AES-GCM (a system framework), a bundle writer, a key QR code | L. Run it after B as B's "sync" source |
| **E** Hosted backend holding the data | Free-tier database or API | Puts private recordings on a third party, against on-device by default and the Private rule. Free tiers sleep or expire (the Grok lapse risk). Adds an account and a dependency | — | Reject |

**MCP or connector so ChatGPT or Claude can query Keeper.** Both need a URL they can reach on the internet, and only C exposed publicly or E provides one. Both are rejected. Sending query results to a cloud model is also the same as an off-phone export (#32). The fitting route is local-only: a stdio MCP server run beside B on the laptop, reading the same local folder, for Claude Desktop. That would be new scope with a new runtime, so it needs owner approval. Mark ChatGPT and Claude web connectors "Won't" for now.

### Phased plan
**Phase 1 (about a week): A plus B stage 1, with no Swift changes and no phone data.**
- Add `site/`: a landing page, install guide (Signulous steps from README.md), a "What leaves your iPhone" table and a "Moving from Limitless" checklist, all in our own words (finding `site-content-privacy-table`). Add a path-filtered Pages workflow and no analytics.
- Add `site/lifelog/`: plain JS with no dependencies and a strict CSP. It opens an api_export.py folder (`lifelogs/YYYY-MM-DD/page-NNNN.json`, `audio/...`, see HistoryFormat.swift:3-25) and verifies sha256 against `_complete.json`, as LimitlessExportFolder.swift:211-215 does. It also has a demo mode that uses made-up data.
- Screens to rebuild in our own layout, re-implemented rather than copied (copying would need a NOTICE entry):
  - day page with conversation cards grouped by part of day
  - speech-density strip
  - shaded month calendar
  - quick find with natural-language dates
  - search hits with the line before and after
  - click a sentence to play, continuing across a conversation's files, with `mediaSession`
  - hash routes
  - PWA manifest
- Leave out Ask (it needs cloud consent), deletion and settings.
- Test Ogg Opus playback in the browsers the owner uses (Limitful guide.md:106-107).
- Exit criteria:
  - The CSP is verified in DevTools (no requests leave the page).
  - Nothing from a third party loads on that origin.
  - Parity plan :20 and :129 are amended to add a scoped web row.

**Phase 2 (2–3 weeks): B with official exports.** Add an official-export reader in JS and in PendantHistory, after checking a real export tree, because the two sources disagree (docs/limitless-web-app-map.md:63 against Limitful `importer.py:1-14`). Infer the timezone offset from the data.

**Phase 3 (blocked on #32): a Keeper bundle.** Add an "Export for Keeper Web" option in Swift. It uses the 6b archive-end evidence (docs/keeper-ai-design.md:437), leaves Private out at the source check, and writes a folder in Files that the viewer opens. Optionally it can be encrypted (D) and dropped into iCloud Drive.

**Phase 4 (optional):** a local stdio MCP server over the same folder. This needs approval.

### Decisions the owner needs to make
1. Which host. Recommended: GitHub Pages from the repo. Should chatgpt.site be retired or redirected? Is grok.me wanted at all?
2. Approve publishing Pages publicly and adding the web row to the parity plan.
3. Does she have an official Limitless export, or only api_export.py output?
4. When #32 reopens, should web viewing be one of its approved exits, and is encryption (D) required?
5. Is a local MCP server for Claude Desktop in scope? (It needs a runtime and possibly an SDK dependency.)
6. Confirm that C (phone as server) and E (hosted backend) are both Won't.
7. Check that iCloud Drive offload (ICloudRecordingStore.swift) doesn't already put Private-marked recordings in iCloud. I couldn't confirm either way, and if it does, it sets a precedent for D.

Sources: [grok.com Build post](https://grok.com/news/grok-build-for-everyone), [B12 Grok guide](https://www.b12.io/resource-center/ai-how-to-guides/how-to-build-a-website-with-grok/), [Datastudios Grok Build](https://www.datastudios.org/post/grok-build-free-access-app-creation-publishing-models-and-current-limits), [OpenAI ChatGPT Sites help](https://help.openai.com/en/articles/20001339-creating-and-using-chatgpt-sites), [FreeTier Atlas: Groq](https://freetier-atlas.pages.dev/en/tools/groq/), [Appwrite free static hosting](https://appwrite.io/blog/post/best-free-static-website-hosting)
