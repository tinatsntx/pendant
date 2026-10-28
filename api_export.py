"""Download-only exporter for the Limitless Developer API.

Second Phase 0 export channel: pulls lifelogs (JSON) and Pendant audio
(Ogg Opus) for a date range into a local folder, and can resume where it
left off. It shares the Limitless cloud with the in-app export, so it is a
second way in, not an independent backup.

Safety
  - Sends GET requests only, to an explicit allowlist of two paths. The API's
    DELETE endpoints (lifelogs, chats) are never called.
  - Reads the API key from the LIMITLESS_API_KEY environment variable. The key
    is never printed or written to disk.
  - Never deletes anything. Each file is written to a .part file, flushed to
    disk, then renamed into place. A saved audio file is never overwritten;
    only lifelog pages for a day not yet marked complete (such as today) are
    refreshed on the next run.
  - Skips audio windows that ended less than --settle-hours ago, because the
    Pendant may still be syncing them.

Layout of the output folder
  lifelogs/YYYY-MM-DD/page-0001.json   raw API responses, unmodified
  lifelogs/YYYY-MM-DD/_complete.json   marker written once a past day is done
  audio/YYYY-MM-DD/HHMM-HHMM.ogg       raw Ogg Opus, unmodified
  audio/YYYY-MM-DD/_windows.jsonl      one line per audio window checked
  _runs/<timestamp>.json               summary of each run

Verify the result with: python archive_verify.py scan OUT --out REPORT_DIR

Standard library only (Python 3.11+).
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

TOOL_VERSION = "0.1.0"
DEFAULT_BASE_URL = "https://api.limitless.ai"
# The only requests this tool can make. Everything else is refused.
ALLOWED_PATHS = frozenset({"/v1/lifelogs", "/v1/download-audio"})
MAX_WINDOW_MS = 2 * 60 * 60 * 1000          # API limit per audio request
PAGE_LIMIT = 10                            # docs disagree (10 vs 100); 10 is safe for both
MIN_INTERVAL_S = 0.4                       # 180 requests/min per key
MAX_RETRIES = 6


class FatalApiError(Exception):
    """Stop the whole run (for example, the key was rejected)."""


class Client:
    def __init__(self, base_url: str, api_key: str, min_interval: float = MIN_INTERVAL_S,
                 sleep=time.sleep):
        self.base_url = base_url.rstrip("/")
        self._api_key = api_key
        self.min_interval = min_interval
        self.sleep = sleep
        self._last = 0.0
        self.requests = 0

    def __repr__(self) -> str:  # keep the key out of any traceback or log
        return f"Client({self.base_url!r})"

    def get(self, path: str, params: dict) -> tuple[int, bytes]:
        """GET an allowlisted path. Returns (status, body) for 200 and 404."""
        if path not in ALLOWED_PATHS:
            raise ValueError(f"refusing request to non-allowlisted path {path!r}")
        url = f"{self.base_url}{path}?{urllib.parse.urlencode(params)}"
        for attempt in range(MAX_RETRIES):
            wait = self.min_interval - (time.monotonic() - self._last)
            if wait > 0:
                self.sleep(wait)
            self._last = time.monotonic()
            self.requests += 1
            request = urllib.request.Request(url, method="GET", headers={
                "X-API-Key": self._api_key,
                "User-Agent": f"pendant-api-export/{TOOL_VERSION}",
            })
            try:
                with urllib.request.urlopen(request, timeout=120) as resp:
                    return resp.status, resp.read()
            except urllib.error.HTTPError as err:
                body = err.read()
                if err.code == 404:
                    return 404, body
                if err.code == 401:
                    raise FatalApiError("the API key was rejected (401); check LIMITLESS_API_KEY")
                if err.code == 429:
                    self.sleep(_retry_after(body))
                    continue
                if err.code >= 500:
                    self.sleep(min(60, 2 ** attempt))
                    continue
                raise FatalApiError(f"HTTP {err.code} for {path}: {body[:200]!r}")
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                self.sleep(min(60, 2 ** attempt))
                continue
        raise FatalApiError(f"giving up on {path} after {MAX_RETRIES} attempts")


def _retry_after(body: bytes) -> float:
    try:
        return max(1.0, float(json.loads(body).get("retryAfter", 60)))
    except (ValueError, AttributeError):
        return 60.0


# --------------------------------------------------------------------------
# Files

def write_atomic(path: Path, data: bytes) -> str:
    """Write data durably and return its SHA-256."""
    path.parent.mkdir(parents=True, exist_ok=True)
    part = path.with_name(path.name + ".part")
    with open(part, "wb") as fh:
        fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(part, path)
    return hashlib.sha256(data).hexdigest()


def append_line(path: Path, record: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(record) + "\n")
        fh.flush()
        os.fsync(fh.fileno())


def read_lines(path: Path) -> list[dict]:
    if not path.exists():
        return []
    records = []
    for line in path.read_text(encoding="utf-8").splitlines():
        try:
            records.append(json.loads(line))
        except json.JSONDecodeError:
            pass  # a torn last line from an interrupted run; that window is redone
    return records


# --------------------------------------------------------------------------
# Export steps

def days_between(first: dt.date, last: dt.date):
    day = first
    while day <= last:
        yield day
        day += dt.timedelta(days=1)


def local_midnight_ms(day: dt.date) -> int:
    """Epoch ms of local midnight on `day` (uses this computer's time zone)."""
    return int(dt.datetime(day.year, day.month, day.day).astimezone().timestamp() * 1000)


def export_lifelogs(client: Client, out: Path, day: dt.date, timezone: str,
                    today: dt.date) -> dict:
    folder = out / "lifelogs" / day.isoformat()
    marker = folder / "_complete.json"
    if marker.exists():
        return {"day": day.isoformat(), "skipped": True}
    params = {"date": day.isoformat(), "timezone": timezone, "direction": "asc",
              "limit": PAGE_LIMIT, "includeMarkdown": "true",
              "includeHeadings": "true", "includeContents": "true"}
    pages, count, cursor = [], 0, None
    while True:
        query = dict(params, cursor=cursor) if cursor else params
        status, body = client.get("/v1/lifelogs", query)
        if status != 200:
            raise FatalApiError(f"lifelogs for {day} returned HTTP {status}")
        payload = json.loads(body)
        page_name = f"page-{len(pages) + 1:04d}.json"
        pages.append({"file": page_name, "sha256": write_atomic(folder / page_name, body)})
        count += len(payload.get("data", {}).get("lifelogs", []))
        cursor = (payload.get("meta", {}).get("lifelogs", {}) or {}).get("nextCursor")
        if not cursor:
            break
    # Today's list is still growing, so it is never marked complete.
    if day < today:
        write_atomic(marker, json.dumps({"day": day.isoformat(), "lifelogs": count,
                                         "pages": pages, "timezone": timezone}).encode())
    return {"day": day.isoformat(), "lifelogs": count, "pages": len(pages)}


def audio_windows(day: dt.date) -> list[tuple[int, int]]:
    start = local_midnight_ms(day)
    end = local_midnight_ms(day + dt.timedelta(days=1))
    windows = []
    while start < end:
        windows.append((start, min(start + MAX_WINDOW_MS, end)))
        start = windows[-1][1]
    return windows


def window_name(start_ms: int, end_ms: int) -> str:
    def hhmm(ms):
        return dt.datetime.fromtimestamp(ms / 1000).astimezone().strftime("%H%M")
    return f"{hhmm(start_ms)}-{hhmm(end_ms) if hhmm(end_ms) != '0000' else '2400'}"


def export_audio(client: Client, out: Path, day: dt.date, now_ms: int,
                 settle_ms: int, recheck_empty: bool) -> dict:
    folder = out / "audio" / day.isoformat()
    ledger = folder / "_windows.jsonl"
    done = {}
    for rec in read_lines(ledger):
        done[rec["start_ms"]] = rec
    stats = {"day": day.isoformat(), "saved": 0, "empty": 0, "skipped": 0, "unsettled": 0}
    for start_ms, end_ms in audio_windows(day):
        if end_ms > now_ms - settle_ms:
            stats["unsettled"] += 1
            continue
        previous = done.get(start_ms)
        if previous and (previous["status"] == "saved" or
                         (previous["status"] == "empty" and not recheck_empty)):
            stats["skipped"] += 1
            continue
        status, body = client.get("/v1/download-audio", {
            "audioSource": "pendant", "startMs": start_ms, "endMs": end_ms})
        record = {"start_ms": start_ms, "end_ms": end_ms,
                  "checked": dt.datetime.now().astimezone().isoformat(timespec="seconds")}
        if status == 200 and body:
            name = f"{window_name(start_ms, end_ms)}.ogg"
            target = folder / name
            if target.exists():
                # Never overwrite a saved file; keep a second version alongside.
                name = f"{window_name(start_ms, end_ms)}.recheck-{int(time.time())}.ogg"
                target = folder / name
            record.update(status="saved", file=name, bytes=len(body),
                          sha256=write_atomic(target, body))
            stats["saved"] += 1
        else:
            record.update(status="empty", http=status)
            stats["empty"] += 1
        append_line(ledger, record)
    return stats


# --------------------------------------------------------------------------
# Command line

def parse_day(text: str) -> dt.date:
    try:
        return dt.date.fromisoformat(text)
    except ValueError:
        raise argparse.ArgumentTypeError(f"expected YYYY-MM-DD, got {text!r}")


def main(argv: list[str] | None = None, sleep=time.sleep, now_ms: int | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--from", dest="first", type=parse_day, required=True)
    parser.add_argument("--to", dest="last", type=parse_day, required=True)
    parser.add_argument("--timezone", required=True,
                        help="IANA time zone for lifelog days, e.g. America/Chicago")
    parser.add_argument("--out", required=True, help="output folder (created if needed)")
    parser.add_argument("--what", choices=["all", "lifelogs", "audio"], default="all")
    parser.add_argument("--settle-hours", type=float, default=24,
                        help="skip audio windows that ended less than this long ago")
    parser.add_argument("--recheck-empty", action="store_true",
                        help="ask again for windows that previously had no audio")
    parser.add_argument("--base-url", default=DEFAULT_BASE_URL, help=argparse.SUPPRESS)
    opts = parser.parse_args(argv)

    api_key = os.environ.get("LIMITLESS_API_KEY", "").strip()
    if not api_key:
        print("error: set the LIMITLESS_API_KEY environment variable first", file=sys.stderr)
        return 2
    if opts.first > opts.last:
        print("error: --from is after --to", file=sys.stderr)
        return 2

    out = Path(opts.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    client = Client(opts.base_url, api_key, sleep=sleep)
    now = now_ms if now_ms is not None else int(time.time() * 1000)
    today = dt.datetime.fromtimestamp(now / 1000).astimezone().date()
    started = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    summary = {"tool_version": TOOL_VERSION, "started": started, "from": str(opts.first),
               "to": str(opts.last), "timezone": opts.timezone, "lifelogs": [], "audio": []}
    status = 0
    try:
        for day in days_between(opts.first, opts.last):
            if opts.what in ("all", "lifelogs"):
                summary["lifelogs"].append(export_lifelogs(client, out, day, opts.timezone, today))
            if opts.what in ("all", "audio"):
                summary["audio"].append(export_audio(client, out, day, now,
                                                     int(opts.settle_hours * 3600 * 1000),
                                                     opts.recheck_empty))
            print(f"{day}: done ({client.requests} requests so far)", file=sys.stderr)
    except FatalApiError as err:
        print(f"stopped: {err}", file=sys.stderr)
        summary["stopped"] = str(err)
        status = 1
    except KeyboardInterrupt:
        print("interrupted; run the same command again to resume", file=sys.stderr)
        summary["stopped"] = "interrupted"
        status = 130
    summary["finished"] = dt.datetime.now().astimezone().isoformat(timespec="seconds")
    summary["requests"] = client.requests
    write_atomic(out / "_runs" / f"{started.replace(':', '')}.json",
                 json.dumps(summary, indent=1).encode())
    saved = sum(a.get("saved", 0) for a in summary["audio"])
    unsettled = sum(a.get("unsettled", 0) for a in summary["audio"])
    print(f"{'Finished' if status == 0 else 'Stopped'}: {saved} audio file(s) saved, "
          f"{unsettled} window(s) left for a later run, {client.requests} request(s).")
    return status


if __name__ == "__main__":
    sys.exit(main())
