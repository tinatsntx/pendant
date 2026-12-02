"""Read-only verifier for Limitless data and Pendant Keeper USB exports.

The export folder is only ever opened for reading. Everything this tool
produces goes into a separate report folder, which must not sit inside the
export folder.

Commands
  scan EXPORT_DIR --out REPORT_DIR
      Hash every file (and every member of every .zip), check each Ogg Opus
      file's structure, optionally decode it fully with ffmpeg, parse every
      JSON file, check Pendant Keeper raw pages against raw-manifest.json,
      and write manifest.json + report.md to REPORT_DIR.

  check-copy MANIFEST COPY_DIR [--sample N]
      Re-hash a backup copy against a manifest and list missing, changed and
      extra files. Use it for the two-copy and restore checks.

Exit status: 0 = clean scan or matching copy, 1 = integrity errors, 2 = usage
error, 3 = intact Keeper export with unresolved capture evidence (scan only).

Standard library only (Python 3.11+). ffmpeg is optional and used only for
the full decode check.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import io
import json
import os
import random
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

TOOL_VERSION = "0.4.0"
CHUNK = 1024 * 1024
RAW_MANIFEST = "raw-manifest.json"
KEEPER_MANIFEST = "export-manifest.json"
EVIDENCE_KINDS = ("unverified", "quarantine", "conflicts")
RAW_PAGE_PATH = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}/[A-Za-z0-9-]+/[0-9]+\.page")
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


def is_link(path: Path) -> bool:
    # Directory junctions can redirect a Windows USB scan just like symbolic links.
    info = path.lstat()
    return stat.S_ISLNK(info.st_mode) or (
        os.name == "nt" and info.st_reparse_tag == stat.IO_REPARSE_TAG_MOUNT_POINT)


def export_files(root: Path):
    for folder, subdirs, names in os.walk(root):
        directory = Path(folder)
        for name in subdirs.copy():
            path = directory / name
            if is_link(path):
                subdirs.remove(name)
                yield path
        for name in names:
            path = directory / name
            if is_link(path) or path.is_file():
                yield path


def scan_file(root: Path, path: Path, opts: argparse.Namespace,
              scratch: Path) -> list[dict]:
    rel = path.relative_to(root).as_posix()
    entry = _new_entry(rel, kind_of(path.name))
    if is_link(path):
        entry["errors"].append("symbolic link in export")
        return [entry]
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


def verify_raw_manifest(root: Path, entries: list[dict], *, evidence_only: bool = False) -> None:
    top_level = {entry["path"]: entry for entry in entries if "member_of" not in entry}
    raw = {path: entry for path, entry in top_level.items() if path.startswith("raw/")}
    manifest = top_level.get(RAW_MANIFEST)
    if manifest is None:
        first_page = min(raw, default=None)
        if first_page is not None:
            raw[first_page]["errors"].append("raw-page export is missing raw-manifest.json")
        return
    errors = manifest["errors"]
    if errors:
        return
    try:
        data = (root / RAW_MANIFEST).read_bytes()
        if hashlib.sha256(data).hexdigest() != manifest["sha256"]:
            errors.append("raw manifest changed during scan")
            return
        document = json.loads(data)
    except (ValueError, OSError) as exc:
        errors.append(f"unreadable raw manifest: {exc}")
        return
    rows = document.get("files") if isinstance(document, dict) else None
    if not isinstance(rows, list) or (not rows and not evidence_only):
        errors.append("expected a nonempty files array in the raw manifest")
        return

    listed = set()
    for row in rows:
        path = row.get("path") if isinstance(row, dict) else None
        if not isinstance(path, str) or not RAW_PAGE_PATH.fullmatch(path):
            errors.append(f"invalid raw manifest path: {path!r}")
            continue
        rel = f"raw/{path}"
        if rel in listed:
            errors.append(f"duplicate raw manifest path: {rel}")
            continue
        listed.add(rel)
        digest = row.get("sha256")
        if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
            errors.append(f"invalid SHA-256 for raw page: {rel}")
        elif rel not in raw:
            errors.append(f"missing raw page: {rel}")
        elif raw[rel].get("sha256") != digest:
            raw[rel]["errors"].append("SHA-256 mismatch against raw-manifest.json")
    for rel in raw.keys() - listed:
        raw[rel]["errors"].append("raw file not listed in raw-manifest.json")


def keeper_inventory(root: Path, files: dict, raw: dict, evidence: set[str]) -> bool:
    """Check the complete Keeper inventory and identify a valid evidence-only export."""
    manifest = json.loads((root / KEEPER_MANIFEST).read_bytes())
    records = manifest["files"]
    expected = {record["path"]: record["sha256"] for record in records}
    present = {p: e.get("sha256") for p, e in files.items() if p != KEEPER_MANIFEST}
    if not isinstance(records, list) or len(expected) != len(records) or expected != present:
        raise ValueError("export manifest differs from the complete file inventory")
    evidence_only = bool(evidence) and not raw
    if "evidenceOnly" in manifest and manifest["evidenceOnly"] is not evidence_only:
        raise ValueError("evidenceOnly disagrees with the raw inventory")
    ledger_path = "ledger/ledger.jsonl"
    if RAW_MANIFEST not in files or ledger_path not in files:
        raise ValueError("missing Keeper raw manifest or consolidated ledger")
    if not files[ledger_path]["errors"]:
        ledger = {}
        with (root / ledger_path).open("rb") as stream:
            for line in stream:
                row = json.loads(line)
                if row["rawPath"] in ledger:
                    raise ValueError("duplicate raw page in ledger")
                ledger[row["rawPath"]] = row["sha256"]
        if ledger != raw:
            raise ValueError("ledger differs from raw pages")
    return evidence_only and manifest.get("evidenceOnly") is True


def check_capture_report(document: dict, raw: dict, evidence: set[str]) -> None:
    if not isinstance(document, dict) or not document:
        raise ValueError("empty or invalid capture report")
    if "snapshot" in document:
        if document["snapshot"]["committedPages"] != len(raw) or evidence:
            raise ValueError("snapshot differs from raw pages or evidence inventory")
        return
    if sorted(document["evidencePaths"]) != sorted(evidence):
        raise ValueError("capture evidence inventory differs from report")
    if document["conflictEvidence"] not in evidence or document["conflictOriginal"] not in raw:
        raise ValueError("missing reported conflict or original page")
    count = document["pagesPerSession"]
    scopes = set(document["scopeDirectories"])
    if type(count) is not int or count <= 0 or not scopes or len(scopes) != len(document["scopeDirectories"]):
        raise ValueError("invalid session ranges in report")
    missing = document["missing"]
    lost = {row["rawPath"] for row in missing}
    if len(lost) != len(missing) or raw.keys() & lost:
        raise ValueError("reported missing pages are duplicated or present")
    if any(row["evidencePath"] not in evidence for row in missing if "evidencePath" in row):
        raise ValueError("reported missing page evidence is absent")
    # Account for every (scope, index) once, including routes on different days.
    identities = set()
    for path in raw.keys() | lost:
        if not isinstance(path, str) or not path.startswith("raw/") or not RAW_PAGE_PATH.fullmatch(path[4:]):
            raise ValueError(f"invalid reported page path: {path}")
        _, _, scope, filename = path.split("/")
        index = int(filename[:-5])
        if scope not in scopes or index >= count or (scope, index) in identities:
            raise ValueError(f"page outside the reported session range or duplicated: {path}")
        identities.add((scope, index))
    if len(identities) != count * len(scopes):
        raise ValueError("reported session ranges have unaccounted pages")


def verify_keeper_export(root: Path, entries: list[dict]) -> None:
    files = {e["path"]: e for e in entries if "member_of" not in e}
    evidence = {p for p in files if p.startswith("evidence/")}
    raw = {p: e.get("sha256") for p, e in files.items() if p.startswith("raw/")}
    inventory = files.get(KEEPER_MANIFEST)
    legacy = {p for p in files if p.partition("/")[0] in EVIDENCE_KINDS}
    if legacy and (raw or RAW_MANIFEST in files or inventory):
        files[min(legacy)]["errors"].append("capture evidence outside the Keeper evidence inventory")
    evidence_only = False
    if inventory is None:
        capture_folders = tuple(f"evidence/{kind}/" for kind in EVIDENCE_KINDS)
        captures = sorted(p for p in evidence if p.startswith(capture_folders))
        if captures or "ledger/ledger.jsonl" in files:
            path = captures[0] if captures else "ledger/ledger.jsonl"
            files[path]["errors"].append("missing Keeper export-manifest.json")
    elif not inventory["errors"]:
        try:
            evidence_only = keeper_inventory(root, files, raw, evidence)
        except (KeyError, TypeError, ValueError, OSError) as exc:
            inventory["errors"].append(f"invalid Keeper inventory: {exc}")
    verify_raw_manifest(root, entries, evidence_only=evidence_only)
    report = files.get("report.json")
    if report is not None and not report["errors"] and (inventory or RAW_MANIFEST in files):
        try:
            document = json.loads((root / "report.json").read_bytes())
            check_capture_report(document, raw, evidence)
        except (KeyError, TypeError, ValueError, OSError) as exc:
            report["errors"].append(f"inconsistent report.json: {exc}")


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
                 opts: argparse.Namespace) -> int:
    days = build_days(entries)
    bad = [e for e in entries if e["errors"]]
    paths = {e["path"] for e in entries if "member_of" not in e}
    evidence = KEEPER_MANIFEST in paths and any(path.startswith("evidence/") for path in paths)
    status = 1 if bad else 3 if evidence else 0
    result = {0: "PASS: no integrity errors found.",
              1: "FAIL: integrity errors found. Do not treat this export as a verified copy.",
              3: "NOT CLEAN: file integrity verified; unresolved capture evidence is present."}[status]
    warn = [e for e in entries if e["warnings"]]
    audio = [e for e in entries if e["kind"] == "audio"]
    manifest = {
        "tool": "archive_verify", "tool_version": TOOL_VERSION,
        "created": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "export_root": str(root),
        "options": {"ffmpeg_decode": bool(opts.ffmpeg), "python_crc": opts.python_crc},
        "files": entries, "days": days, "result": result,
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
        result,
        "",
    ]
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
    return status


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
    files = sorted(export_files(root))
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
    verify_keeper_export(root, entries)
    entries.sort(key=lambda e: e["path"])
    status = write_report(out, root, entries, opts)
    label = {0: "PASS", 1: "FAIL", 3: "NOT CLEAN"}[status]
    print(f"{label}: report written to {out / 'report.md'}")
    return status


def cmd_check_copy(opts: argparse.Namespace) -> int:
    keeper = Path(opts.manifest).name == "export-manifest.json"
    manifest = json.loads(Path(opts.manifest).read_text(encoding="utf-8"))
    copy_root = Path(opts.copy_dir).resolve()
    expected = {e["path"]: e for e in manifest["files"] if "member_of" not in e}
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
        extra = sorted(present - set(expected))
    print(f"Checked {len(paths)} file(s) in {copy_root}: {ok} match")
    for label, items in (("MISSING", missing), ("CHANGED", changed), ("EXTRA", extra)):
        for rel in items:
            print(f"  {label}: {rel}")
    failed = bool(missing or changed or (keeper and set(extra) - {"export-manifest.json"}))
    if failed:
        print("FAIL: copy does not match")
    elif keeper and any(path.startswith("evidence/") for path in expected):
        print("MATCH: copy matches the manifest and contains unresolved capture evidence")
    else:
        print("PASS: copy matches the manifest")
    return 1 if failed else 0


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
    opts = parser.parse_args(argv)
    return opts.func(opts)


if __name__ == "__main__":
    sys.exit(main())
