# <img src="docs/brand/pendant-keeper-app-icon.png" width="44" height="44" align="absmiddle" alt=""> Pendant Keeper

Pendant Keeper is an iPhone app that keeps a Limitless Pendant working after the Limitless service ends. It copies recordings from the Pendant over Bluetooth, transcribes them on the iPhone so you can search them and jump to the moment you heard, and writes daily notes with Apple's on-device models. Its AI settings can also connect Claude, OpenAI or a model on your Mac, but every feature starts on the iPhone, and text leaves it only for a feature you switch over. The app's code is in [`ios/`](ios/), and setup and everyday use are explained in [`ios/PendantKeeper/README.md`](ios/PendantKeeper/README.md).

[**Pendant Keeper website**](https://pendant-keeper.tinatsntx.chatgpt.site/) · [Logos and app icon](docs/brand/)

## Installing and updating

GitHub Actions builds Pendant Keeper as an unsigned IPA file, and you install it on your iPhone with Signulous, a service that signs apps for you. No Mac is needed. To install or update:

1. In the repo's [**Actions**](https://github.com/tinatsntx/pendant/actions) tab, open the **Keeper IPA** workflow and pick the latest successful run on `main`.
2. Download the **Pendant-Keeper-unsigned-ipa** artifact (GitHub keeps it for 30 days), unzip it to get the `.ipa`, and upload that to Signulous.
3. The file is named `Pendant-Keeper-<version>-<build>-<commit>-unsigned.ipa`: the build number is the Actions run number, and the commit is the short commit ID.
4. Install only from runs on `main` titled **Install: Pendant Keeper build …**. Never install a file that starts with `TEST-`: those are test builds from pull requests or from manual runs on other branches (run title "TEST build … do not install", shown as **PK TEST** on the home screen).

Each update installs over the existing app and keeps its recordings, as long as Signulous signs it with the same account as the copy already on your phone. If iOS refuses an update, keep the app you have. Don't delete it, because deleting it erases its recordings. **Pendant** tab → **Archive** → **About** (at the bottom) shows the installed version, build and commit.

For developers: builds made on a Mac are the same app. Install them through Signulous too: iOS only accepts an update signed by the same account as the installed app, and installing straight from Xcode would be refused. See [`ios/PendantKeeper/README.md`](ios/PendantKeeper/README.md).

## Export tools

Tools for keeping a Limitless Pendant useful after the Limitless service ends, under Tina's control.
The plans and reviews behind it are in [`docs/`](docs/):

- `pendant-plan.md`: Claude's original independent plan, unchanged.
- `critique-claude-vs-iris.md`: Claude's critique of its own plan and Iris's.
- `claude-plan-for-iris-review.md`: the review packet sent to Iris.
- `claude-response-to-iris-round2.md`: Claude's round-2 response to Iris.
- `limitless-web-app-map.md`: a map of the Limitless web app's screens, covering navigation and settings only.
- `iphone-app-plan.md`: the plan for Codex to build the iPhone app, with gated milestones, copy-ready Codex prompts and Claude's Mac review checklist.
- `keeper-ai-design.md`: the design for Keeper's translation, Ask chat, suggestions and pluggable model providers, with the owner's decisions. Phase 1a, the offline model layer, is in `ios/PendantAssistant`.
- `keeper-real-page-sync.md`: why Keeper's first real-Pendant sync stayed incomplete, and how recording-boundary pages and the open newest page are now handled.

### `archive_verify.py`: check a Limitless data export before trusting it

The tool only **reads** the export folder. It never renames, unzips, edits or deletes anything there, and it refuses to write its report inside that folder.

A scan does the following:
- Records a SHA-256 fingerprint of every file, and of every file inside each `.zip`, in `manifest.json`.
- Walks every Ogg Opus file page by page to check its structure, and works out its duration.
- Fully decodes each audio file with **ffmpeg**, with Ogg checksum checking on, if ffmpeg is installed.
- Parses every JSON file and counts lifelog records per day.
- Writes `report.md`. It contains PASS or FAIL, any errors, a day-by-day table (records, audio files, audio duration), the days that need explaining, and what the report **cannot** prove.

Requirements: Python 3.11+ (standard library only). ffmpeg is optional but recommended.

#### 1. Verify a downloaded export

Save each export download into its own folder and leave it untouched. Then run:

```bash
python archive_verify.py scan "D:\path\to\export-folder" --out "C:\path\to\pendant-reports\export-2026-10"
```

- The exit status is `0` for PASS and `1` if any file has an integrity error.
- Start with `report.md`; `manifest.json` holds the full detail.
- Options:
  - `--no-decode` skips the ffmpeg decode (faster, weaker).
  - `--python-crc` also checks every Ogg page checksum in Python (slow; useful if ffmpeg is unavailable).
  - `--jobs N` sets how many files are checked at once.

#### 2. Verify each backup copy

After copying the export to a backup drive, check the copy against the manifest from step 1:

```bash
python archive_verify.py check-copy "C:\path\to\pendant-reports\export-2026-10\manifest.json" "E:\path\to\backup-copy"
```

- It re-hashes every file and lists any that are **MISSING**, **CHANGED** or **EXTRA**.
- For a quick spot-check (for example a restore test), add `--sample 20`.

#### What PASS does and does not mean

PASS means every file read back intact and every audio file decoded. It does **not** prove the export is complete. Audio that never reached the Limitless cloud, such as recordings still waiting on the Pendant, cannot appear in any export. The report's "Days to explain" section lists the gaps to account for by hand.

### `api_export.py`: second export channel through the Limitless API

This downloads lifelogs (raw JSON) and Pendant audio (raw Ogg Opus) for a date range. It uses the same Limitless cloud as the in-app export, so it is a **second way in, not an independent backup**. Its value is a cross-check, plus files laid out day by day.

**Safety rules built in:**
- **GET requests only**, to just two paths: `/v1/lifelogs` and `/v1/download-audio`. The API's DELETE endpoints are never called, and a test enforces this.
- **The key comes only from the `LIMITLESS_API_KEY` environment variable.** It is never printed or saved.
- **Nothing is deleted, and saved audio is never overwritten.** A late re-check that finds new audio is saved alongside the old file as a second version.
- **Recent audio waits.** Audio windows that ended less than 24 h ago are skipped (`--settle-hours`), because the Pendant may still be syncing them. Run the command again later to pick them up.
- **Resumable.** If a run stops, run the same command again; finished days and windows are skipped.

**Running it (PowerShell).** The key is typed at a prompt, so it doesn't land in your command history. Your Developers page already lists two keys. If you don't have one of them saved, creating a new key is your decision.

```powershell
$env:LIMITLESS_API_KEY = Read-Host "Paste Limitless API key"
python api_export.py --from 2026-01-01 --to 2026-10-28 --timezone America/Chicago --out "C:\path\to\LimitlessArchive\api-export"
Remove-Item Env:LIMITLESS_API_KEY
```

- Use your real first day for `--from`. `--timezone` sets which calendar day each lifelog belongs to.
- **For the final top-up:** after the last official sync, run the same command with a later `--to`, adding `--recheck-empty` and `--settle-hours 0`.
- **Then verify it** like any export:

```powershell
python archive_verify.py scan "C:\path\to\LimitlessArchive\api-export" --out "C:\path\to\pendant-reports\api-export"
```

**Request volume:** each day takes 12 audio requests (2-hour windows) plus one or more lifelog requests, at most about 150 a minute. A year of data takes roughly half an hour.

### Tests

The tests use synthetic tones, synthetic JSON and a local fake API server only. No real recordings, account or key are involved.

```bash
python -m unittest discover -s tests -v
```
