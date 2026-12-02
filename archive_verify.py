"""Read-only verifier for a Limitless data export (JSON + Ogg Opus audio).

The export folder is only ever opened for reading. Everything this tool
produces goes into a separate report folder, which must not sit inside the
export folder.

Commands
  scan EXPORT_DIR --out REPORT_DIR
      Hash every file (and every member of every .zip), check each Ogg Opus
      file's structure, optionally decode it fully with ffmpeg, parse every
      JSON file, and write manifest.json + report.md to REPORT_DIR.

  check-copy MANIFEST COPY_DIR [--sample N]
      Re-hash a backup copy against a manifest and list missing, changed and
      extra files. Use it for the two-copy and restore checks.

  pendant-receipt COPY_DIR --device ID --session N --epoch ID --first N --last N
      --challenge UUID --key-file FILE --source-dir DIR
      Flush raw pages on the mounted independent copy and print an authenticated v4 receipt.

Exit status: 0 = no integrity errors, 1 = integrity errors found, 2 = usage error.

Standard library only (Python 3.11+). ffmpeg is optional and used only for
the full decode check.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import hmac
import io
import json
import os
import plistlib
import random
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import uuid
import zipfile
from dataclasses import dataclass
from pathlib import Path

TOOL_VERSION = "0.2.0"
CHUNK = 1024 * 1024
SCRATCH_NAME = ".archive_verify-scratch"
SCRATCH_MARKER = "CREATED_BY_ARCHIVE_VERIFY"
# Scratch folders made by version 0.1.0 (tempfile names) inside a report folder.
LEGACY_SCRATCH = re.compile(r"tmp[a-z0-9_]{8}")
KNOWN_WARNINGS = {
    "stream # has no end-of-stream page":
        "Limitless writes every audio clip without a final end-of-stream marker. "
        "When the full decode check passed, this is not a sign of damage.",
}
AUDIO_EXTS = {".ogg", ".opus", ".oga"}
JSON_EXTS = {".json"}
OPUS_RATE = 48000
DATE_IN_PATH = re.compile(
    r"(20\d{2})[-_./]?(0[1-9]|1[0-2])[-_./]?(0[1-9]|[12]\d|3[01])(?!\d)")
TIME_KEYS = (("startTime", "endTime"), ("start_time", "end_time"))

CANNOT_PROVE = """\
## What this report cannot prove

- That every recording made reached the Limitless cloud. Audio still waiting
  on the Pendant, or never uploaded, cannot appear in any export.
- That the export contains everything the cloud holds. The report can only
  compare what is present against itself (lifelog records vs audio files).
- That a file plays correctly from start to finish, unless the ffmpeg decode
  check ran (see the summary).
- That day assignments match your local calendar: lifelog days use each
  timestamp's own UTC offset, and audio days come from file or folder names.
- That two exports (in-app and API) are independent backups. Both come from
  the same Limitless cloud.
"""


# --------------------------------------------------------------------------
# Ogg / Opus structure

def _make_ogg_crc_table() -> list[int]:
    table = []
    for i in range(256):
        r = i << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x04C11DB7) if r & 0x80000000 else (r << 1)
        table.append(r & 0xFFFFFFFF)
    return table


_OGG_CRC_TABLE = _make_ogg_crc_table()


def ogg_crc(data: bytes, crc: int = 0) -> int:
    """Ogg page CRC: polynomial 0x04C11DB7, initial value 0, not reflected."""
    table = _OGG_CRC_TABLE
    for b in data:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ table[((crc >> 24) ^ b) & 0xFF]
    return crc


def _read_exact(stream, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = stream.read(n - len(buf))
        if not chunk:
            break
        buf += chunk
    return bytes(buf)


def check_ogg(stream, verify_crc: bool = False) -> dict:
    """Walk an Ogg stream page by page. Never raises on bad data; records it."""
    errors: list[str] = []
    warnings: list[str] = []
    streams: dict[int, dict] = {}
    pages = crc_errors = 0
    while True:
        header = _read_exact(stream, 27)
        if not header:
            break
        if len(header) < 27:
            errors.append(f"truncated page header after page {pages}")
            break
        if header[:4] != b"OggS":
            errors.append(f"lost page sync after page {pages}")
            break
        if header[4] != 0:
            errors.append(f"unknown Ogg version {header[4]} at page {pages}")
            break
        header_type = header[5]
        granule, serial, seq, crc_field = struct.unpack_from("<qIII", header, 6)
        segment_table = _read_exact(stream, header[26])
        body_len = sum(segment_table)
        body = _read_exact(stream, body_len)
        if len(segment_table) < header[26] or len(body) < body_len:
            errors.append(f"truncated page body at page {pages}")
            break
        pages += 1
        if verify_crc:
            zeroed = header[:22] + b"\x00\x00\x00\x00" + header[26:]
            if ogg_crc(body, ogg_crc(segment_table, ogg_crc(zeroed))) != crc_field:
                crc_errors += 1
        st = streams.get(serial)
        if st is None:
            st = {"opus": False, "pre_skip": 0, "last_seq": None, "seq_gaps": 0,
                  "last_granule": None, "eos": False}
            streams[serial] = st
            if body.startswith(b"OpusHead") and len(body) >= 12:
                st["opus"] = True
                st["pre_skip"] = struct.unpack_from("<H", body, 10)[0]
        if st["last_seq"] is not None and seq != (st["last_seq"] + 1) & 0xFFFFFFFF:
            st["seq_gaps"] += 1
        st["last_seq"] = seq
        if granule != -1:
            st["last_granule"] = granule
        if header_type & 0x04:
            st["eos"] = True

    duration = 0.0
    for serial, st in streams.items():
        if not st["opus"]:
            errors.append(f"logical stream {serial:#x} is not Opus")
            continue
        if st["last_granule"] is not None:
            duration += max(0, st["last_granule"] - st["pre_skip"]) / OPUS_RATE
        if st["seq_gaps"]:
            errors.append(f"{st['seq_gaps']} page sequence gap(s) in stream {serial:#x}")
        if not st["eos"]:
            warnings.append(f"stream {serial:#x} has no end-of-stream page")
    if pages == 0 and not errors:
        errors.append("no Ogg pages found")
    if crc_errors:
        errors.append(f"{crc_errors} page CRC mismatch(es)")
    return {"pages": pages, "streams": len(streams), "duration_s": round(duration, 3),
            "crc_checked": verify_crc, "errors": errors, "warnings": warnings}


def ffmpeg_decode(ffmpeg: str, path: Path, timeout: int = 3600) -> list[str]:
    """Fully decode with ffmpeg; return its error lines (empty = clean)."""
    cmd = [ffmpeg, "-nostdin", "-hide_banner", "-v", "error",
           "-err_detect", "crccheck", "-i", str(path), "-f", "null", "-"]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True,
                              errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        return [f"ffmpeg timed out after {timeout}s"]
    lines = [ln.strip() for ln in proc.stderr.splitlines() if ln.strip()]
    if proc.returncode != 0 and not lines:
        lines = [f"ffmpeg exited with status {proc.returncode}"]
    return lines[:20]


# --------------------------------------------------------------------------
# JSON

def _parse_time(value) -> dt.datetime | None:
    if not isinstance(value, str):
        return None
    try:
        return dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None


def iter_time_records(obj):
    """Yield (start, end) datetimes for every dict that carries a start time."""
    stack = [obj]
    while stack:
        cur = stack.pop()
        if isinstance(cur, dict):
            for start_key, end_key in TIME_KEYS:
                start = _parse_time(cur.get(start_key))
                if start is not None:
                    yield start, _parse_time(cur.get(end_key))
                    break
            stack.extend(cur.values())
        elif isinstance(cur, list):
            stack.extend(cur)


def check_json(data: bytes) -> dict:
    try:
        obj = json.loads(data.decode("utf-8-sig"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        return {"errors": [f"invalid JSON: {exc}"], "records": []}
    records = []
    for start, end in iter_time_records(obj):
        span = (end - start).total_seconds() if end and end >= start else None
        records.append({"day": start.date().isoformat(), "span_s": span})
    return {"errors": [], "records": records}


# --------------------------------------------------------------------------
# Per-file work

def day_from_path(rel: str) -> str | None:
    matches = DATE_IN_PATH.findall(rel)
    if not matches:
        return None
    y, m, d = matches[-1]
    try:
        return dt.date(int(y), int(m), int(d)).isoformat()
    except ValueError:
        return None


def kind_of(name: str) -> str:
    ext = Path(name).suffix.lower()
    if ext in AUDIO_EXTS:
        return "audio"
    if ext in JSON_EXTS:
        return "json"
    if ext == ".zip":
        return "zip"
    return "other"


def is_os_metadata(rel: str) -> bool:
    name = rel.rsplit("/", 1)[-1]
    return name == ".DS_Store" or name.startswith("._")


def _check_content(entry: dict, data_path: Path | None, data: bytes | None,
                   opts: argparse.Namespace) -> None:
    """Fill in audio/JSON checks for one file or zip member."""
    if entry["kind"] == "audio":
        if data is not None:
            ogg = check_ogg(io.BytesIO(data), verify_crc=opts.python_crc)
        else:
            with open(data_path, "rb") as fh:
                ogg = check_ogg(fh, verify_crc=opts.python_crc)
        entry["ogg"] = ogg
        entry["errors"] += ogg["errors"]
        entry["warnings"] += ogg["warnings"]
        if opts.ffmpeg and data_path is not None:
            decode = ffmpeg_decode(opts.ffmpeg, data_path)
            entry["decoded"] = not decode
            entry["errors"] += [f"decode: {line}" for line in decode]
    elif entry["kind"] == "json":
        if data is None:
            data = data_path.read_bytes()
        result = check_json(data)
        entry["errors"] += result["errors"]
        entry["records"] = result["records"]


def _new_entry(rel: str, kind: str) -> dict:
    return {"path": rel, "kind": kind, "day": day_from_path(rel),
            "errors": [], "warnings": []}


def keeper_evidence_error(rel: str, digest: str) -> str | None:
    if not rel.startswith("evidence/"):
        return None
    match = re.fullmatch(r"evidence/(?:unverified|conflicts|quarantine)/[0-9]+-([0-9a-f]{64})\.page", rel)
    if not match or match[1] != digest:
        return "evidence bytes do not match the digest in the capture filename"
    return None


def scan_file(root: Path, path: Path, opts: argparse.Namespace,
              scratch: Path) -> list[dict]:
    rel = path.relative_to(root).as_posix()
    if is_os_metadata(rel):
        return [_new_entry(rel, "ignored")]
    # Interrupted writes may have any extension and may end mid-record. Their
    # integrity comes from the Keeper export manifest, not a content decoder.
    recovered = rel.startswith("recovery/pending/") and (root / "export-manifest.json").is_file()
    entry = _new_entry(rel, "other" if recovered else kind_of(path.name))
    digest = hashlib.sha256()
    size = 0
    with open(path, "rb") as fh:
        while chunk := fh.read(CHUNK):
            digest.update(chunk)
            size += len(chunk)
    entry["size"] = size
    entry["sha256"] = digest.hexdigest()
    if rel.startswith(("evidence/unverified/", "evidence/conflicts/", "evidence/quarantine/")) or (
            rel.startswith("evidence/") and (root / "export-manifest.json").is_file()):
        problem = keeper_evidence_error(rel, entry["sha256"])
        if problem:
            entry["errors"].append(problem)
    if entry["kind"] != "zip":
        _check_content(entry, path, None, opts)
        return [entry]

    entries = [entry]
    try:
        with zipfile.ZipFile(path) as zf:
            for info in zf.infolist():
                if info.is_dir():
                    continue
                if is_os_metadata(info.filename):
                    entries.append(_new_entry(f"{rel}!{info.filename}", "ignored"))
                    continue
                member = _new_entry(f"{rel}!{info.filename}", kind_of(info.filename))
                member["day"] = day_from_path(info.filename) or entry["day"]
                member["size"] = info.file_size
                member["member_of"] = rel
                m_digest = hashlib.sha256()
                tmp_path = None
                try:
                    # Audio members are copied to the report's scratch folder so
                    # ffmpeg can read them; the export itself is never written.
                    needs_file = member["kind"] == "audio" and opts.ffmpeg
                    keep_bytes = member["kind"] in ("audio", "json") and not needs_file
                    buf = bytearray() if keep_bytes else None
                    out = None
                    if needs_file:
                        fd, name = tempfile.mkstemp(suffix=Path(info.filename).suffix,
                                                    dir=scratch)
                        out = os.fdopen(fd, "wb")
                        tmp_path = Path(name)
                    with zf.open(info) as src:
                        while chunk := src.read(CHUNK):
                            m_digest.update(chunk)
                            if buf is not None:
                                buf += chunk
                            if out is not None:
                                out.write(chunk)
                    if out is not None:
                        out.close()
                    member["sha256"] = m_digest.hexdigest()
                    _check_content(member, tmp_path, bytes(buf) if buf is not None else None,
                                   opts)
                except (zipfile.BadZipFile, OSError, EOFError) as exc:
                    member["errors"].append(f"zip member unreadable: {exc}")
                finally:
                    if tmp_path is not None:
                        tmp_path.unlink(missing_ok=True)
                entries.append(member)
    except zipfile.BadZipFile as exc:
        entry["errors"].append(f"not a readable zip: {exc}")
    return entries


# --------------------------------------------------------------------------
# Reports

def build_days(entries: list[dict]) -> dict[str, dict]:
    days: dict[str, dict] = {}

    def day(key):
        return days.setdefault(key, {"records": 0, "record_span_s": 0.0,
                                     "audio_files": 0, "audio_s": 0.0,
                                     "audio_errors": 0})

    for e in entries:
        for rec in e.get("records", []):
            d = day(rec["day"])
            d["records"] += 1
            d["record_span_s"] += rec["span_s"] or 0.0
        if e["kind"] == "audio":
            d = day(e["day"] or "undated")
            d["audio_files"] += 1
            d["audio_s"] += e.get("ogg", {}).get("duration_s", 0.0)
            d["audio_errors"] += bool(e["errors"])
    return dict(sorted(days.items()))


def warning_kind(text: str) -> str:
    """Group warnings that differ only in a stream serial number."""
    return re.sub(r"0x[0-9a-f]+", "#", text)


def write_report(out: Path, root: Path, entries: list[dict],
                 opts: argparse.Namespace, ignored: list[str], cloud: list[dict]) -> int:
    days = build_days(entries)
    bad = [e for e in entries if e["errors"]]
    warn = [e for e in entries if e["warnings"]]
    audio = [e for e in entries if e["kind"] == "audio"]
    manifest = {
        "tool": "archive_verify", "tool_version": TOOL_VERSION,
        "created": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "export_root": str(root),
        "options": {"ffmpeg_decode": bool(opts.ffmpeg), "python_crc": opts.python_crc},
        "files": entries, "days": days, "ignored": ignored, "inICloudDrive": cloud,
    }
    (out / "manifest.json").write_text(json.dumps(manifest, indent=1), encoding="utf-8")

    def hours(seconds: float) -> str:
        s = int(round(seconds))
        return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}"

    lines = [
        "# Export verification report", "",
        f"- Export folder: `{root}`",
        f"- Created: {manifest['created']} (archive_verify {TOOL_VERSION})",
        f"- Files hashed: {sum(1 for e in entries if 'member_of' not in e)}"
        f" top-level, {sum(1 for e in entries if 'member_of' in e)} inside zips",
        f"- Audio files: {len(audio)}, total duration "
        f"{hours(sum(e.get('ogg', {}).get('duration_s', 0) for e in audio))} (h:mm:ss)",
        f"- Full decode with ffmpeg: {'yes' if opts.ffmpeg else 'NO - structure checks only'}",
        f"- Page CRCs checked in Python: {'yes' if opts.python_crc else 'no'}"
        + (" (ffmpeg checks them during decode)" if opts.ffmpeg else ""),
        f"- **Files with integrity errors: {len(bad)}**",
        f"- Files with warnings: {len(warn)}", "",
        "## Result", "",
        "PASS: no integrity errors found." if not bad else
        "FAIL: integrity errors found. Do not treat this export as a verified copy.",
        "",
    ]
    if cloud:
        lines += ["## Originals in iCloud Drive", "",
                  "These pages are indexed here. Their bytes were omitted from the export and could not be checked.", ""]
        lines += [f"- `{item['path']}` — SHA-256 `{item['sha256']}`" for item in cloud] + [""]
    if ignored:
        lines += ["## Ignored OS metadata", ""] + [f"- `{rel}`" for rel in ignored] + [""]
    if bad:
        lines += ["## Errors", ""]
        lines += [f"- `{e['path']}`: " + "; ".join(e["errors"][:5]) for e in bad[:200]]
        lines.append("")
    if warn:
        kinds: dict[str, list[str]] = {}
        for e in warn:
            for w in e["warnings"]:
                kinds.setdefault(warning_kind(w), []).append(e["path"])
        lines += ["## Warnings by type", "",
                  "Every file with each warning is listed in manifest.json.", "",
                  "| Warning | Files | Example file |", "|---|---|---|"]
        for kind, paths in sorted(kinds.items(), key=lambda kv: -len(kv[1])):
            lines.append(f"| {kind} | {len(paths)} | `{paths[0]}` |")
        lines.append("")
        for kind in kinds:
            if kind in KNOWN_WARNINGS:
                note = KNOWN_WARNINGS[kind]
                if not opts.ffmpeg:
                    note += (" The decode check did not run this time, so a truncated"
                             " file cannot be ruled out.")
                lines += [f"- *{kind}*: {note}"]
        lines.append("")
    lines += ["## By day", "",
              "Durations are h:mm:ss. Record span is for information only: conversation"
              " spans include silence and need not match stored audio.", "",
              "| Day | Lifelog records | Record span | Audio files | Audio duration | Audio files with errors |",
              "|---|---|---|---|---|---|"]
    for key, d in days.items():
        lines.append(f"| {key} | {d['records']} | {hours(d['record_span_s'])} | "
                     f"{d['audio_files']} | {hours(d['audio_s'])} | {d['audio_errors']} |")
    no_audio = [k for k, d in days.items() if d["records"] and not d["audio_files"]]
    no_records = [k for k, d in days.items() if d["audio_files"] and not d["records"]
                  and k != "undated"]
    lines += ["", "## Days to explain", "",
              f"- Days with lifelog records but no audio: {', '.join(no_audio) or 'none'}",
              f"- Days with audio but no lifelog records: {', '.join(no_records) or 'none'}",
              f"- Audio files with no date in their name: {days.get('undated', {}).get('audio_files', 0)}",
              "", CANNOT_PROVE]
    (out / "report.md").write_text("\n".join(lines), encoding="utf-8")
    return 1 if bad else 0


# --------------------------------------------------------------------------
# Commands

def _is_within(child: Path, parent: Path) -> bool:
    try:
        child.relative_to(parent)
        return True
    except ValueError:
        return False


def prepare_scratch(out: Path) -> Path | None:
    """Make an empty scratch folder in `out` for zip members being decoded.

    A folder left by a run that was killed is removed first, but only if it
    carries this tool's marker file. Returns None for a folder that does not.
    """
    scratch = out / SCRATCH_NAME
    if scratch.exists():
        if not (scratch / SCRATCH_MARKER).is_file():
            return None
        shutil.rmtree(scratch)
        print("note: removed temporary files left by an interrupted earlier run",
              file=sys.stderr)
    scratch.mkdir()
    (scratch / SCRATCH_MARKER).write_text(
        "Temporary copies of zip members, made while decoding. Safe to delete.\n",
        encoding="utf-8")
    return scratch


def cloud_listing(manifest: dict, root: Path) -> list[dict]:
    """Cloud entries are separate from the verified physical inventory and must match the ledger."""
    if not isinstance(manifest, dict):
        raise ValueError("invalid export manifest")
    cloud = manifest.get("inICloudDrive", [])
    if not isinstance(cloud, list):
        raise ValueError("invalid iCloud Drive listing")
    included = {item["path"]: item["sha256"] for item in manifest["files"]}
    if not cloud and not {"raw-manifest.json", "ledger/ledger.jsonl"}.issubset(included):
        return []
    records = {item["path"]: item["sha256"] for item in cloud}
    if len(records) != len(cloud) or records.keys() & included.keys():
        raise ValueError("overlapping or duplicate iCloud Drive listing")
    ledger = {}
    with (root / "ledger/ledger.jsonl").open(encoding="utf-8") as ledger_file:
        for line in ledger_file:
            row = json.loads(line)
            path = row["rawPath"]
            if path in records and row["verified"] is not True:
                raise ValueError("iCloud Drive entry is unverified in the ledger")
            ledger[path] = row["sha256"]
    for path, digest in records.items():
        if (not re.fullmatch(r"raw/[0-9]{4}-[0-9]{2}-[0-9]{2}/[A-Za-z0-9-]+/[0-9]+\.page", path)
                or not re.fullmatch(r"[a-f0-9]{64}", digest) or ledger.get(path) != digest):
            raise ValueError("iCloud Drive entry differs from the verified ledger")
    if ledger != records | {p: h for p, h in included.items() if p.startswith("raw/")}:
        raise ValueError("raw inventory differs from the ledger")
    raw_manifest = json.loads((root / "raw-manifest.json").read_bytes())
    if not isinstance(raw_manifest, dict):
        raise ValueError("invalid raw manifest")
    raw = raw_manifest.get("inICloudDrive", [])
    if len(raw) != len(cloud) or {"raw/" + r["path"]: r["sha256"] for r in raw} != records:
        raise ValueError("iCloud Drive listing differs from the raw manifest")
    return cloud


def print_cloud_listing(cloud: list[dict]) -> None:
    for item in cloud:
        print(f"  IN ICLOUD DRIVE (bytes not in export): {item['path']}  {item['sha256']}")


def cmd_scan(opts: argparse.Namespace) -> int:
    root = Path(opts.export_dir).resolve()
    out = Path(opts.out).resolve()
    if not root.is_dir():
        print(f"error: {root} is not a folder", file=sys.stderr)
        return 2
    if _is_within(out, root):
        print("error: the report folder must be outside the export folder", file=sys.stderr)
        return 2
    if opts.no_decode:
        opts.ffmpeg = None
    else:
        opts.ffmpeg = opts.ffmpeg or shutil.which("ffmpeg")
        if not opts.ffmpeg:
            print("warning: ffmpeg not found; only structure checks will run "
                  "(add --python-crc to verify page CRCs, slowly)", file=sys.stderr)
    out.mkdir(parents=True, exist_ok=True)
    scratch = prepare_scratch(out)
    if scratch is None:
        print(f"error: {out / SCRATCH_NAME} exists but was not made by this tool; "
              "move it aside and run again", file=sys.stderr)
        return 2
    for old in sorted(p for p in out.iterdir() if p.is_dir() and LEGACY_SCRATCH.fullmatch(p.name)):
        print(f"note: {old} looks like temporary files left by archive_verify 0.1.0 "
              "(copies of audio from the export). It was not touched; it is safe to delete.",
              file=sys.stderr)
    files = sorted(p for p in root.rglob("*") if p.is_file())
    entries: list[dict] = []
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=opts.jobs) as pool:
            futures = {pool.submit(scan_file, root, p, opts, scratch): p for p in files}
            for n, fut in enumerate(concurrent.futures.as_completed(futures), 1):
                path = futures[fut]
                try:
                    entries += fut.result()
                except OSError as exc:
                    entry = _new_entry(path.relative_to(root).as_posix(), kind_of(path.name))
                    entry["errors"].append(f"unreadable: {exc}")
                    entries.append(entry)
                print(f"[{n}/{len(files)}] {path.relative_to(root)}", file=sys.stderr)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    entries.sort(key=lambda e: e["path"])
    ignored = [e["path"] for e in entries if e["kind"] == "ignored"]
    entries = [e for e in entries if e["kind"] != "ignored"]
    for rel in ignored:
        print(f"  IGNORED: {rel}")
    keeper_manifest = root / "export-manifest.json"
    cloud = []
    if keeper_manifest.is_file():
        manifest_entry = next(e for e in entries if e["path"] == keeper_manifest.name)
        try:
            keeper = json.loads(keeper_manifest.read_bytes())
            cloud = cloud_listing(keeper, root)
            records = keeper["files"]
            records = [record for record in records if not is_os_metadata(record["path"])]
            expected = {record["path"]: record["sha256"] for record in records}
            present = {e["path"]: e.get("sha256") for e in entries
                       if "member_of" not in e and e["path"] != keeper_manifest.name}
            if len(expected) != len(records) or expected != present:
                manifest_entry["errors"].append("export manifest differs from the complete file inventory")
        except (KeyError, TypeError, ValueError, OSError) as exc:
            manifest_entry["errors"].append(f"unreadable export manifest: {exc}")
    print_cloud_listing(cloud)
    status = write_report(out, root, entries, opts, ignored, cloud)
    print(f"{'PASS' if status == 0 else 'FAIL'}: report written to {out / 'report.md'}")
    return status


def cmd_check_copy(opts: argparse.Namespace) -> int:
    keeper = Path(opts.manifest).name == "export-manifest.json"
    manifest = json.loads(Path(opts.manifest).read_text(encoding="utf-8"))
    copy_root = Path(opts.copy_dir).resolve()
    try:
        cloud = cloud_listing(manifest, copy_root) if keeper else manifest.get("inICloudDrive", [])
        print_cloud_listing(cloud)
    except (KeyError, TypeError, ValueError, OSError) as exc:
        print(f"FAIL: invalid iCloud Drive listing ({exc})")
        return 1
    inventory = {e["path"]: e for e in manifest["files"] if "member_of" not in e}
    ignored = {rel for rel in inventory if is_os_metadata(rel)}
    expected = {rel: e for rel, e in inventory.items() if rel not in ignored}
    paths = sorted(expected)
    if opts.sample and opts.sample < len(paths):
        paths = sorted(random.sample(paths, opts.sample))
    missing, changed, ok = [], [], 0
    for rel in paths:
        target = copy_root / rel
        if not target.is_file():
            missing.append(rel)
            continue
        digest = hashlib.sha256()
        with open(target, "rb") as fh:
            while chunk := fh.read(CHUNK):
                digest.update(chunk)
        if (digest.hexdigest() == expected[rel].get("sha256")
                and not (keeper and keeper_evidence_error(rel, digest.hexdigest()))):
            ok += 1
        else:
            changed.append(rel)
    extra = []
    if not opts.sample:
        present = {p.relative_to(copy_root).as_posix()
                   for p in copy_root.rglob("*") if p.is_file()}
        ignored.update(rel for rel in present if is_os_metadata(rel))
        extra = sorted(present - set(expected) - ignored)
    print(f"Checked {len(paths)} file(s) in {copy_root}: {ok} match")
    for rel in sorted(ignored):
        print(f"  IGNORED: {rel}")
    for label, items in (("MISSING", missing), ("CHANGED", changed), ("EXTRA", extra)):
        for rel in items:
            print(f"  {label}: {rel}")
    failed = bool(missing or changed or (keeper and set(extra) - {"export-manifest.json"}))
    print("PASS: copy matches the manifest" if not failed else "FAIL: copy does not match")
    return 1 if failed else 0


@dataclass(frozen=True)
class ReceiptVolume:
    identity: str
    mount: Path
    disks: frozenset[str]
    windows_path: str | None = None


def linux_mount(path: Path) -> tuple[Path, str, str]:
    def unescape(value: str) -> str:
        return re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), value)

    best = None
    for line in Path("/proc/mounts").read_text(errors="surrogateescape").splitlines():
        source, target, kind, *_ = line.split()
        mount = Path(unescape(target))
        if path.is_relative_to(mount) and (best is None or len(mount.parts) >= len(best[0].parts)):
            best = (mount, kind, unescape(source))
    if best is None:
        raise ValueError("could not identify the Linux mount")
    return best


def linux_disks(device: int, source: str) -> frozenset[str]:
    def backing_disks(node: Path) -> set[str]:
        node = node.resolve(strict=True)
        if (node / "partition").exists():
            node = node.parent
        slaves = node / "slaves"
        members = list(slaves.iterdir()) if slaves.is_dir() else []
        if members:
            return set().union(*(backing_disks(member) for member in members))
        return {node.name}

    try:
        if source.startswith("/dev/"):
            info = os.stat(source)
            if stat.S_ISBLK(info.st_mode):
                device = info.st_rdev
    except OSError:
        pass  # The block-device node may be hidden in a mount namespace.
    try:
        return frozenset(backing_disks(Path(f"/sys/dev/block/{os.major(device)}:{os.minor(device)}")))
    except OSError:
        return frozenset()


def mac_mount(path: Path) -> tuple[Path, str, str, bool]:
    import ctypes as c

    class StatFS(c.Structure):
        _fields_ = [("bsize", c.c_uint32), ("iosize", c.c_int32), ("counts", c.c_uint64 * 5),
                    ("fsid", c.c_int32 * 2), ("owner", c.c_uint32), ("type", c.c_uint32),
                    ("flags", c.c_uint32), ("subtype", c.c_uint32), ("kind", c.c_char * 16),
                    ("mount", c.c_char * 1024), ("source", c.c_char * 1024), ("reserved", c.c_uint32 * 8)]

    libc = c.CDLL(None, use_errno=True)
    statfs = getattr(libc, "statfs$INODE64", None) or libc.statfs
    statfs.argtypes = (c.c_char_p, c.POINTER(StatFS))
    data = StatFS()
    if statfs(os.fsencode(path), c.byref(data)) != 0:
        error = c.get_errno()
        raise OSError(error, os.strerror(error), path)
    return Path(os.fsdecode(data.mount)), os.fsdecode(data.kind), os.fsdecode(data.source), bool(data.flags & 0x1000)


def mac_disks(source: str, kind: str) -> frozenset[str]:
    def diskutil(*argv: str) -> dict:
        try:
            data = subprocess.check_output(["/usr/sbin/diskutil", *argv],
                                           stderr=subprocess.DEVNULL, timeout=5)
            result = plistlib.loads(data)
        except (OSError, ValueError, subprocess.SubprocessError, plistlib.InvalidFileException):
            return {}
        return result if isinstance(result, dict) else {}

    def info(identifier: str) -> dict:
        if not isinstance(identifier, str) or not re.fullmatch(r"(?:/dev/)?disk[0-9]+(?:s[0-9]+)*", identifier):
            return {}
        return diskutil("info", "-plist", identifier)

    def container_stores(container: str) -> list:
        # An APFS volume (for example /dev/disk3s5) usually names only its
        # synthesized container. Ask the container, then the APFS list.
        if not isinstance(container, str) or not re.fullmatch(r"disk[0-9]+", container):
            return []
        stores = info(container).get("APFSPhysicalStores")
        if isinstance(stores, list) and stores:
            return stores
        containers = diskutil("apfs", "list", "-plist").get("Containers")
        for entry in containers if isinstance(containers, list) else []:
            if isinstance(entry, dict) and entry.get("ContainerReference") == container:
                stores = entry.get("PhysicalStores")
                return stores if isinstance(stores, list) else []
        return []

    volume = info(source)
    backing = [volume]
    if kind == "apfs":
        # The APFS container's virtual disk number is different from its physical stores.
        stores = volume.get("APFSPhysicalStores")
        if not isinstance(stores, list) or not stores:
            stores = container_stores(volume.get("APFSContainerReference") or volume.get("ParentWholeDisk"))
        # No resolvable physical store leaves `backing` empty, so the caller fails closed.
        backing = [info(store.get("APFSPhysicalStore", store.get("DeviceIdentifier", "")))
                   for store in stores if isinstance(store, dict)]
    disks = set()
    for item in backing:
        disk = item.get("ParentWholeDisk") or (item.get("DeviceIdentifier") if item.get("WholeDisk") else None)
        if not disk or not re.fullmatch(r"disk[0-9]+", disk):
            return frozenset()
        whole = info(disk)
        if any("disk image" in str(entry.get("BusProtocol", "")).casefold() or
               entry.get("VirtualOrPhysical") == "Virtual" for entry in (item, whole)):
            raise ValueError("volume is backed by a virtual disk, disk image or RAM disk")
        if not whole:
            return frozenset()
        disks.add(disk)
    return frozenset(disks)


class UnsupportedWindowsDrive(ValueError):
    """The destination is a recognized remote, optical, or RAM drive."""


def windows_volume(root: Path, *, destination: bool) -> ReceiptVolume:
    import ctypes
    from ctypes import wintypes

    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    get_mount_path = kernel.GetVolumePathNameW
    get_mount_path.argtypes = (wintypes.LPCWSTR, wintypes.LPWSTR, wintypes.DWORD)
    get_mount_path.restype = wintypes.BOOL
    get_volume_name = kernel.GetVolumeNameForVolumeMountPointW
    get_volume_name.argtypes = get_mount_path.argtypes
    get_volume_name.restype = wintypes.BOOL
    get_drive_type = kernel.GetDriveTypeW
    get_drive_type.argtypes = (wintypes.LPCWSTR,)
    get_drive_type.restype = wintypes.UINT
    mount = ctypes.create_unicode_buffer(32768)
    volume = ctypes.create_unicode_buffer(64)
    if not get_mount_path(str(root), mount, len(mount)):
        raise ctypes.WinError(ctypes.get_last_error())
    drive_type = get_drive_type(mount.value)
    if drive_type not in (2, 3):  # DRIVE_REMOVABLE, DRIVE_FIXED
        if destination:
            if drive_type in (4, 5, 6):  # DRIVE_REMOTE, DRIVE_CDROM, DRIVE_RAMDISK
                raise UnsupportedWindowsDrive("destination must be a local disk (no network or RAM drives)")
            raise ValueError(f"could not identify the Windows drive type ({drive_type})")
        return ReceiptVolume(mount.value.casefold(), Path(mount.value), frozenset())
    if not get_volume_name(mount.value, volume, len(volume)):
        raise ctypes.WinError(ctypes.get_last_error())
    device_path = volume.value.rstrip("\\")
    guid = re.fullmatch(r"\\\\\?\\Volume\{([0-9A-Fa-f-]{36})\}", device_path)
    if guid is None:
        raise ValueError("unexpected Windows volume name")
    disks = windows_disk_extents(kernel, device_path)
    if not disks:
        raise ValueError("could not identify the physical disks for the Windows volume")
    return ReceiptVolume("windows:" + str(uuid.UUID(guid[1])), Path(mount.value), disks, device_path)


def windows_volume_handle(kernel, path: str, access: int):
    import ctypes
    from ctypes import wintypes

    create = kernel.CreateFileW
    create.argtypes = (wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, wintypes.LPVOID,
                       wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE)
    create.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = (wintypes.HANDLE,)
    kernel.CloseHandle.restype = wintypes.BOOL
    handle = create(path, access, 3, None, 3, 0, None)  # share reads/writes, OPEN_EXISTING
    if handle == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    return handle


def windows_disk_extents(kernel, path: str) -> frozenset[str]:
    import ctypes as c
    from ctypes import wintypes as w

    class Extent(c.Structure):
        _fields_ = [("disk", w.DWORD), ("offset", c.c_int64), ("length", c.c_int64)]

    class Extents(c.Structure):
        _fields_ = [("count", w.DWORD), ("items", Extent * 256)]

    handle = windows_volume_handle(kernel, path, 0)
    try:
        ioctl = kernel.DeviceIoControl
        ioctl.argtypes = (w.HANDLE, w.DWORD, w.LPVOID, w.DWORD, w.LPVOID, w.DWORD, w.LPDWORD, w.LPVOID)
        ioctl.restype = w.BOOL
        data, returned = Extents(), w.DWORD()
        # IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS, synchronous (lpOverlapped is NULL).
        if not ioctl(handle, 0x560000, None, 0, c.byref(data), c.sizeof(data), c.byref(returned), None):
            raise c.WinError(c.get_last_error())
        if not 0 < data.count <= len(data.items) or returned.value < Extents.items.offset + data.count * c.sizeof(Extent):
            raise ValueError("invalid Windows disk extents response")
        return frozenset(str(item.disk) for item in data.items[:data.count])
    finally:
        kernel.CloseHandle(handle)


def receipt_volume(path: Path, device: int, *, destination: bool) -> ReceiptVolume:
    if os.name == "nt":
        return windows_volume(path, destination=destination)
    if sys.platform.startswith("linux"):
        mount, kind, source = linux_mount(path)
        disks = linux_disks(device, source)
        # A Btrfs mount source identifies only one member of a possible multi-disk filesystem.
        local_disk = kind in {"ext2", "ext3", "ext4", "xfs", "f2fs", "vfat", "exfat", "ntfs3"}
        if destination and not local_disk:
            raise ValueError(f"unsupported destination filesystem ({kind})")
        if any(re.fullmatch(r"(?:ram|zram|loop|nbd|rbd|drbd)[0-9]+", disk) for disk in disks):
            raise ValueError(f"unsupported filesystem backing device ({kind})")
        if kind == "btrfs" or (local_disk and not disks):
            raise ValueError(f"could not identify all backing disks for the filesystem ({kind})")
    elif sys.platform == "darwin":
        mount, kind, source, local = mac_mount(path)
        if destination and (not local or kind not in {"apfs", "hfs", "msdos", "exfat"} or not source.startswith("/dev/disk")):
            raise ValueError(f"unsupported destination filesystem or backing device ({kind})")
        disks = mac_disks(source, kind)
        if local and source.startswith("/dev/disk") and not disks:
            raise ValueError("could not identify the physical disks for the macOS volume")
    else:
        raise ValueError("cannot check local-disk backing on this OS")
    return ReceiptVolume(f"posix:{device}", mount, disks)


def read_receipt_key(path: Path) -> bytes:
    known_roots = {"dropbox", "google drive", "google drive for desktop", "my drive", "onedrive", "icloud drive",
                   "googledrive", "iclouddrive", "cloudstorage", "mobile documents", "backups.backupdb",
                   "filehistory", "time machine", "backups"}
    resolved = path.resolve()
    sync_dirs = (Path(value).resolve() for name in ("OneDrive", "OneDriveConsumer", "OneDriveCommercial")
                 if (value := os.environ.get(name)))
    if (any(part.casefold() in known_roots or part.casefold().startswith("onedrive - ")
            for part in (*path.absolute().parts, *resolved.parts)) or
            any(resolved.is_relative_to(directory) for directory in sync_dirs)):
        print("WARNING: the receipt key is under a common sync or backup path; move it to private local storage.", file=sys.stderr)
    with open(path, "rb", opener=None if os.name == "nt" else
              lambda name, flags: os.open(name, flags | os.O_NONBLOCK)) as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("the PC receipt key must be a regular file")
        if os.name == "nt":
            print("WARNING: Windows key ACLs were not checked; verify the key is readable only by your account and trusted system administrators.",
                  file=sys.stderr)
        elif info.st_uid != os.geteuid() or info.st_mode & (stat.S_IRGRP | stat.S_IROTH):
            raise ValueError("the PC receipt key is readable by other users; use a file you own with mode 0600")
        key = stream.read(33)
    if len(key) != 32:
        raise ValueError("the PC receipt key must contain exactly 32 bytes")
    return key


def flush_receipt_directories(directories: set[Path], volume: ReceiptVolume, device: int) -> None:
    if volume.windows_path is not None:
        if any(path.stat().st_dev != device for path in directories):
            raise ValueError("destination directory is on another volume")
        # Win32 FlushFileBuffers requires a writable volume handle and administrator access.
        import ctypes
        from ctypes import wintypes

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        handle = windows_volume_handle(kernel, volume.windows_path, 0x40000000)
        try:
            kernel.FlushFileBuffers.argtypes = (wintypes.HANDLE,)
            kernel.FlushFileBuffers.restype = wintypes.BOOL
            if not kernel.FlushFileBuffers(handle):
                raise ctypes.WinError(ctypes.get_last_error())
        finally:
            kernel.CloseHandle(handle)
    else:
        for path in sorted(directories, key=lambda p: (-len(p.parts), p)):
            fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                if os.fstat(fd).st_dev != device:
                    raise ValueError("destination directory is on another volume")
                os.fsync(fd)
            finally:
                os.close(fd)


def flush_receipt_file(fd: int) -> None:
    os.fsync(fd)
    if sys.platform == "darwin":
        import fcntl

        fcntl.fcntl(fd, fcntl.F_FULLFSYNC)


def receipt_file_state(info: os.stat_result) -> tuple:
    return (info.st_dev, info.st_ino, info.st_nlink, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def cmd_pendant_receipt(opts: argparse.Namespace) -> int:
    try:
        if not all(re.fullmatch(r"[A-Za-z0-9-]{1,80}", value) for value in (opts.device, opts.epoch)):
            raise ValueError("invalid device or epoch")
        if not (0 <= opts.session <= 2**32 - 1 and 0 <= opts.first <= opts.last <= 2**31 - 1):
            raise ValueError("invalid session or index range")
        root = Path(opts.copy_dir).absolute()
        raw = root / "raw"
        marker = root / ".pendant-destination-id"
        if any(p.resolve() != p for p in (root, raw, marker)) or not marker.is_file():
            raise ValueError("the destination and its identity must be directly readable")
        for ancestor in (root, *root.parents):
            if any(os.path.lexists(ancestor / name)
                   for name in ("ledger", ".archive-writer", ".writer-lock", ".fault-reserve")) or (
                       ancestor.name.lower().startswith("trial-") and os.path.lexists(ancestor / "report.json")
                   ):
                raise ValueError("copy raw pages to a separate PC destination outside the phone archive or trial export")
        challenge = str(uuid.UUID(opts.challenge))
        device = root.stat().st_dev
        source = Path(opts.source_dir).resolve(strict=True)
        if not source.is_dir():
            raise ValueError("the source tree must be an existing directory")
        if root.is_relative_to(source) or source.is_relative_to(root):
            raise ValueError("the destination and source trees must be separate")
        source_device = source.stat().st_dev
        volume = receipt_volume(root, device, destination=True)
        source_volume = receipt_volume(source, source_device, destination=False)
        if source_volume.identity == volume.identity or source_volume.disks & volume.disks:
            raise ValueError("the destination and source share a volume or physical disk")
        key = read_receipt_key(Path(opts.key_file))

        # The Windows CRT requires a writable handle for fsync. No bytes are written.
        mode = "r+b" if os.name == "nt" else "rb"
        snapshots = {}

        def read_and_flush(path: Path, read):
            with path.open(mode) as stream:
                before = os.fstat(stream.fileno())
                if not stat.S_ISREG(before.st_mode) or before.st_dev != device or before.st_nlink != 1:
                    raise ValueError(f"destination file is linked, non-regular or on another volume: {path}")
                result = read(stream)
                flush_receipt_file(stream.fileno())
                snapshots[path] = receipt_file_state(before)
                if receipt_file_state(os.fstat(stream.fileno())) != snapshots[path]:
                    raise ValueError(f"destination file changed during verification: {path}")
                return result

        marker_bytes = read_and_flush(marker, lambda stream: stream.read(129))
        if len(marker_bytes) > 128:
            raise ValueError("the destination identity marker is too long")
        identity = str(uuid.UUID(marker_bytes.decode("utf-8").strip()))
        scope_dir = f"d{len(opts.device)}-{opts.device}-s{opts.session}-e{opts.epoch}"
        hashes = {}
        started = int(dt.datetime.now(dt.timezone.utc).timestamp())
        for day in raw.iterdir():
            if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", day.name):
                continue
            dt.date.fromisoformat(day.name)
            scope = day / scope_dir
            if not scope.exists():
                continue
            if scope.resolve() != scope:
                raise ValueError("linked destination page directory")
            for page in scope.glob("*.page"):
                if not re.fullmatch(r"0|[1-9][0-9]{0,9}", page.stem):
                    continue
                index = int(page.stem)
                if not opts.first <= index <= opts.last:
                    continue
                if index in hashes or page.resolve() != page or not page.is_file():
                    raise ValueError(f"duplicate or linked destination page {index}")
                hashes[index] = read_and_flush(page, lambda stream: hashlib.file_digest(stream, "sha256").hexdigest())
        if len(hashes) != opts.last - opts.first + 1:
            raise ValueError("destination does not contain every requested page")
        digest = hashlib.sha256(
            f"pendant-raw-receipt-v1\n{scope_dir}\n{opts.first}\n{opts.last}\n".encode()).hexdigest()
        for index, page_hash in sorted(hashes.items()):
            digest = hashlib.sha256(f"{digest}\n{index}\n{page_hash}\n".encode()).hexdigest()
        directories = {parent for path in snapshots for parent in path.parents if parent.is_relative_to(root)}
        # Include the parents that make COPY_DIR itself durable. On macOS a path
        # through a firmlink need not be lexically under the reported mount point.
        if root != volume.mount:
            for parent in root.parents:
                if parent.stat().st_dev != device:
                    break
                directories.add(parent)
                if parent == volume.mount:
                    break
        flush_receipt_directories(directories, volume, device)
        if sys.platform == "darwin":
            # Push the hardware write cache after the directory metadata flushes.
            with marker.open(mode) as stream:
                flush_receipt_file(stream.fileno())
        if root.stat().st_dev != device or receipt_volume(root, device, destination=True) != volume:
            raise ValueError("the destination volume changed during verification")
        if source.stat().st_dev != source_device or receipt_volume(source, source_device, destination=False) != source_volume:
            raise ValueError("the source volume changed during verification")
        for path, observed in snapshots.items():
            if path.resolve() != path or receipt_file_state(path.stat()) != observed:
                raise ValueError(f"destination file changed during verification: {path}")
        # Keep these UTF-8 fields in sync with PendantCore's ExportReceipt.
        proof = f"pendant-pc-receipt-v4\n{challenge}\n{identity}\n{started}\n{volume.identity}\n{digest}\n{root}\n"
        authentication = hmac.new(key, proof.encode(), "sha256").hexdigest()
        receipt = json.dumps({
            "version": 4, "scope": {"device": opts.device, "session": opts.session, "epoch": opts.epoch},
            "firstIndex": opts.first, "lastIndex": opts.last, "rangeHash": digest,
            "challenge": challenge,
            "authentication": authentication,
            "destination": {"id": identity, "verifiedAt": started, "pageHashes": hashes,
                            "volumeIdentity": volume.identity, "path": str(root)},
        }, sort_keys=True)
    except (OSError, ValueError) as err:
        print(f"Cannot issue Pendant receipt: {err}", file=sys.stderr)
        return 1
    except Exception as err:  # noqa: BLE001 - fail closed on any unexpected platform or API error.
        print(f"Cannot issue Pendant receipt: unexpected {type(err).__name__}: {err}", file=sys.stderr)
        return 1
    print(receipt)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    scan = sub.add_parser("scan", help="verify an export folder and write a report")
    scan.add_argument("export_dir")
    scan.add_argument("--out", required=True, help="report folder (outside the export)")
    scan.add_argument("--ffmpeg", help="path to ffmpeg (default: found on PATH)")
    scan.add_argument("--no-decode", action="store_true", help="skip the ffmpeg decode")
    scan.add_argument("--python-crc", action="store_true",
                      help="also verify every Ogg page CRC in Python (slow)")
    scan.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 2) // 2))
    scan.set_defaults(func=cmd_scan)
    check = sub.add_parser("check-copy", help="compare a backup copy with a manifest")
    check.add_argument("manifest")
    check.add_argument("copy_dir")
    check.add_argument("--sample", type=int, default=0,
                       help="check only N randomly chosen files")
    check.set_defaults(func=cmd_check_copy)
    pendant = sub.add_parser("pendant-receipt", help="hash raw pages on a mounted independent Pendant copy")
    pendant.add_argument("copy_dir")
    pendant.add_argument("--device", required=True)
    pendant.add_argument("--session", type=int, required=True)
    pendant.add_argument("--epoch", required=True)
    pendant.add_argument("--first", type=int, required=True)
    pendant.add_argument("--last", type=int, required=True)
    pendant.add_argument("--challenge", required=True, help="the active trial's receipt challenge UUID")
    pendant.add_argument("--key-file", required=True, help="the paired PC receipt key file (32 bytes)")
    pendant.add_argument("--source-dir", required=True, help="the actual source tree used to make COPY_DIR")
    pendant.set_defaults(func=cmd_pendant_receipt)
    opts = parser.parse_args(argv)
    return opts.func(opts)


if __name__ == "__main__":
    sys.exit(main())
