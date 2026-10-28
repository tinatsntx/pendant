# Pendant

Tools for keeping a Limitless Pendant useful after the Limitless service ends, under Tina's control.
The plans and reviews behind it are in [`docs/`](docs/):

- `pendant-plan.md`: Claude's original independent plan, unchanged.
- `critique-claude-vs-iris.md`: Claude's critique of its own plan and Iris's.
- `claude-plan-for-iris-review.md`: the review packet sent to Iris.
- `claude-response-to-iris-round2.md`: Claude's round-2 response to Iris.
- `limitless-web-app-map.md`: a map of the Limitless web app's screens, covering navigation and settings only.

## `archive_verify.py`: check a Limitless data export before trusting it

The tool only **reads** the export folder. It never renames, unzips, edits or deletes anything there, and it refuses to write its report inside that folder.

A scan does the following:
- Records a SHA-256 fingerprint of every file, and of every file inside each `.zip`, in `manifest.json`.
- Walks every Ogg Opus file page by page to check its structure, and works out its duration.
- Fully decodes each audio file with **ffmpeg**, with Ogg checksum checking on, if ffmpeg is installed. It is installed on TinaUltra99.
- Parses every JSON file and counts lifelog records per day.
- Writes `report.md`. It contains PASS or FAIL, any errors, a day-by-day table (records, audio files, audio duration), the days that need explaining, and what the report **cannot** prove.

Requirements: Python 3.11+ (standard library only). ffmpeg is optional but recommended.

### 1. Verify a downloaded export

Save each export download into its own folder and leave it untouched. Then run:

```bash
python archive_verify.py scan "D:\LimitlessArchive\export-2026-10" --out "C:\Users\mstin\pendant-reports\export-2026-10"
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
python archive_verify.py check-copy "C:\Users\mstin\pendant-reports\export-2026-10\manifest.json" "E:\LimitlessArchive\export-2026-10"
```

- It re-hashes every file and lists any that are **MISSING**, **CHANGED** or **EXTRA**.
- For a quick spot-check (for example a restore test), add `--sample 20`.

### What PASS does and does not mean

PASS means every file read back intact and every audio file decoded. It does **not** prove the export is complete. Audio that never reached the Limitless cloud, such as recordings still waiting on the Pendant, cannot appear in any export. The report's "Days to explain" section lists the gaps to account for by hand.

### Tests

The tests use synthetic tones and synthetic JSON only; no real recordings.

```bash
python -m unittest discover -s tests -v
```
