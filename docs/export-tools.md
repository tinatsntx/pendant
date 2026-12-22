# Export tools

Two command-line tools for a PC or Mac, written to keep a Limitless Pendant's recordings useful after the Limitless service ends. `archive_verify.py` checks an export, or a copy of one. `api_export.py` downloads one from the Limitless API.

`api_export.py` works only while Limitless's API still answers. The [Limitful](https://github.com/andreibondarev/limitful) project reports that the service ended on December 1, 2026. Checking an export you already have needs no Limitless service.

## `archive_verify.py`: check a Limitless data export before trusting it

The tool only **reads** the export folder. It never renames, unzips, edits or deletes anything there, and it refuses to write its report inside that folder.

A scan does the following:
- Records a SHA-256 fingerprint of every file, and of every file inside each `.zip`, in `manifest.json`.
- Walks every Ogg Opus file page by page to check its structure, and works out its duration.
- Fully decodes each audio file with **ffmpeg**, with Ogg checksum checking on, if ffmpeg is installed.
- Parses every JSON file and counts lifelog records per day.
- Writes `report.md`. It contains PASS or FAIL, any errors, a day-by-day table (records, audio files, audio duration), the days that need explaining, and what the report **cannot** prove.

Requirements: Python 3.11+ (standard library only). ffmpeg is optional but recommended.

### 1. Verify a downloaded export

Save each export download into its own folder and leave it untouched. Then run:

```bash
python archive_verify.py scan "D:\path\to\export-folder" --out "D:\path\to\pendant-reports\export-2026-10"
```

- The exit status is `0` for PASS and `1` if any file has an integrity error.
- Start with `report.md`; `manifest.json` holds the full detail.
- Options:
  - `--no-decode` skips the ffmpeg decode (faster, weaker).
  - `--python-crc` also checks every Ogg page checksum in Python (slow; useful if ffmpeg is unavailable).
  - `--jobs N` sets how many files are checked at once.

### 2. Verify each backup copy

After copying the export to a backup drive, check the copy against the manifest from step 1:

```bash
python archive_verify.py check-copy "D:\path\to\pendant-reports\export-2026-10\manifest.json" "E:\path\to\backup-copy"
```

- It re-hashes every file and lists any that are **MISSING**, **CHANGED** or **EXTRA**.
- For a quick spot-check (for example a restore test), add `--sample 20`.

### What PASS does and does not mean

PASS means every file read back intact and every audio file decoded. It does **not** prove the export is complete. Audio that never reached the Limitless cloud, such as recordings still waiting on the Pendant, cannot appear in any export. The report's "Days to explain" section lists the gaps to account for by hand.

## `api_export.py`: second export channel through the Limitless API

This downloads lifelogs (raw JSON) and Pendant audio (raw Ogg Opus) for a date range. It uses the same Limitless cloud as the in-app export, so it is a **second way in, not an independent backup**. Its value is a cross-check, plus files laid out day by day.

**Safety rules built in:**
- **GET requests only**, to just two paths: `/v1/lifelogs` and `/v1/download-audio`. The API's DELETE endpoints are never called, and a test enforces this.
- **The key comes only from the `LIMITLESS_API_KEY` environment variable.** It is never printed or saved.
- **Nothing is deleted, and saved audio is never overwritten.** A late re-check that finds new audio is saved alongside the old file as a second version.
- **Recent audio waits.** Audio windows that ended less than 24 h ago are skipped (`--settle-hours`), because the Pendant may still be syncing them. Run the command again later to pick them up.
- **Resumable.** If a run stops, run the same command again; finished days and windows are skipped.

**Running it (PowerShell).** The key is typed at a prompt, so it doesn't land in your command history. If you saved a key earlier, use that one. Otherwise you would need to create one on the Developers page of your Limitless account.

```powershell
$env:LIMITLESS_API_KEY = Read-Host "Paste Limitless API key"
python api_export.py --from 2026-01-01 --to 2026-10-28 --timezone America/Chicago --out "D:\path\to\LimitlessArchive\api-export"
Remove-Item Env:LIMITLESS_API_KEY
```

- Use your real first day for `--from`. `--timezone` sets which calendar day each lifelog belongs to.
- **For the final top-up:** after the last official sync, run the same command with a later `--to`, adding `--recheck-empty` and `--settle-hours 0`.
- **Then verify it** like any export:

```powershell
python archive_verify.py scan "D:\path\to\LimitlessArchive\api-export" --out "D:\path\to\pendant-reports\api-export"
```

**Request volume:** each day takes 12 audio requests (2-hour windows) plus one or more lifelog requests, at most about 150 a minute. A year of data takes roughly half an hour.

To read, search and play the folder in a browser, open it in the [Lifelog viewer](https://tinatsntx.github.io/pendant/lifelog.html). Nothing is uploaded.

## Tests

The tests use synthetic tones, synthetic JSON and a local fake API server only. No real recordings, account or key are involved.

```bash
python -m unittest discover -s tests -v
```
