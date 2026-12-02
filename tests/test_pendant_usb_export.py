"""Offline checks for the raw-page manifest written by Pendant Keeper."""

import hashlib
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path


REPO = Path(__file__).resolve().parents[1]
SWIFT_EXPORT = os.environ.get("PENDANT_USB_TEST_EXPORT")
SESSION_EXPORT = REPO / "ios" / "PendantCore" / ".build" / "sync-everything-export.tar"


def scan(source: Path, report: Path) -> tuple[int, dict]:
    result = subprocess.run(
        [sys.executable, str(REPO / "archive_verify.py"), "scan", str(source),
         "--out", str(report), "--no-decode"],
        capture_output=True, text=True,
    )
    if not (report / "manifest.json").exists():
        raise AssertionError(result.stdout + result.stderr)
    manifest = json.loads((report / "manifest.json").read_text(encoding="utf-8"))
    return result.returncode, {entry["path"]: entry for entry in manifest["files"]}


class PendantUSBManifestTest(unittest.TestCase):
    def test_scan_rejects_changed_missing_and_unlisted_usb_pages(self):
        with tempfile.TemporaryDirectory() as folder:
            export = Path(folder) / "export"
            report = Path(folder) / "verification"
            relative = "2026-01-01/synthetic-scope"
            raw = export / "raw" / relative
            raw.mkdir(parents=True)
            paths = [f"{relative}/{i}.page" for i in range(2)]
            data = b"synthetic storage buffer"
            digest = hashlib.sha256(data).hexdigest()
            for path in paths:
                (export / "raw" / path).write_bytes(data)
            manifest = {"files": [{"path": path, "sha256": digest} for path in paths]}
            (export / "raw-manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(scan(export, report)[0], 0)

            (raw / "0.page").write_bytes(b"changed")
            (raw / "1.page").unlink()
            (raw / "2.page").write_bytes(data)
            status, entries = scan(export, report)
            self.assertEqual(status, 1)
            self.assertIn("SHA-256 mismatch", entries[f"raw/{paths[0]}"]["errors"][0])
            self.assertIn(f"missing raw page: raw/{paths[1]}", entries["raw-manifest.json"]["errors"])
            self.assertIn("not listed", entries[f"raw/{relative}/2.page"]["errors"][0])

    def test_scan_requires_a_manifest_and_rejects_invalid_paths(self):
        with tempfile.TemporaryDirectory() as folder:
            export = Path(folder) / "export"
            report = Path(folder) / "verification"
            path = "2026-01-01/synthetic-scope/0.page"
            page = export / "raw" / path
            page.parent.mkdir(parents=True)
            page.write_bytes(b"synthetic storage buffer")
            status, entries = scan(export, report)
            self.assertEqual(status, 1)
            self.assertIn("missing raw-manifest.json", entries[f"raw/{path}"]["errors"][0])

            digest = hashlib.sha256(page.read_bytes()).hexdigest()
            row = {"path": path, "sha256": digest}
            rows = [row, row, {"path": f"../raw/{path}", "sha256": digest}]
            (export / "raw-manifest.json").write_text(json.dumps({"files": rows}), encoding="utf-8")
            status, entries = scan(export, report)
            self.assertEqual(status, 1)
            errors = entries["raw-manifest.json"]["errors"]
            self.assertTrue(any("duplicate raw manifest path" in error for error in errors))
            self.assertTrue(any("invalid raw manifest path" in error for error in errors))


@unittest.skipUnless(SWIFT_EXPORT, "set PENDANT_USB_TEST_EXPORT to a three-page synthetic Keeper export")
class PendantUSBExportRoundTripTest(unittest.TestCase):
    def test_swift_usb_export_passes_archive_scan(self):
        with tempfile.TemporaryDirectory() as folder:
            export = Path(SWIFT_EXPORT)
            status, entries = scan(export, Path(folder))
            self.assertEqual(status, 0, entries)
            expected = json.loads((export / "raw-manifest.json").read_text(encoding="utf-8"))
            report = json.loads((export / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(report["snapshot"]["committedPages"], 3)
            self.assertEqual([Path(row["path"]).name for row in expected["files"]],
                             ["0.page", "1.page", "2.page"])
            self.assertEqual({path for path in entries if path.startswith("raw/")},
                             {f"raw/{row['path']}" for row in expected["files"]})
            for row in expected["files"]:
                entry = entries[f"raw/{row['path']}"]
                self.assertEqual(entry["day"], "2026-01-01")
                self.assertEqual(entry["sha256"], row["sha256"])


@unittest.skipUnless(SESSION_EXPORT.is_file(), "run the Linux PendantCore sync-everything test first")
class SyncEverythingRoundTripTest(unittest.TestCase):
    def test_scan_accounts_for_both_sessions_and_their_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            export = Path(folder) / "export"
            with tarfile.open(SESSION_EXPORT) as archive:
                self.assertTrue(all(item.isdir() or item.isfile() for item in archive))
                archive.extractall(export, filter="data")
            status, entries = scan(export, Path(folder) / "verification")
            self.assertEqual(status, 0, {p: e["errors"] for p, e in entries.items() if e["errors"]})
            report = json.loads((export / "report.json").read_text(encoding="utf-8"))
            count = report["pagesPerSession"]
            self.assertIn(count, (1536, 16_384))
            scopes = [f"d17-synthetic-pendant-s{s}-etrial" for s in (7, 8)]
            self.assertEqual(report["scopeDirectories"], scopes)
            source = {
                f"raw/2026-01-{1 + session + (index >= count // 2):02}/{scope}/{index}.page"
                for session, scope in enumerate(scopes) for index in range(count)
            }
            committed = {p for p in entries if p.startswith("raw/")}
            missing = report["missing"]
            self.assertCountEqual([r["reason"] for r in missing],
                                  ["incomplete fragments", "incomplete fragments", "truncated storage buffer"])
            self.assertEqual(committed, source - {r["rawPath"] for r in missing})
            self.assertEqual(len(committed), len(source) - 3)
            truncated, = (r for r in missing if r["reason"] == "truncated storage buffer")
            evidence = truncated["evidencePath"]
            self.assertEqual({p for p in entries if p.startswith("unverified/")}, {evidence})
            self.assertIn(entries[evidence]["sha256"], evidence)
            self.assertNotEqual(entries[evidence]["sha256"], truncated["sourceSHA256"])
            conflict = report["conflictEvidence"]
            self.assertEqual({p for p in entries if p.startswith("quarantine/")}, {conflict})
            self.assertIn(report["conflictOriginal"], committed)
            self.assertNotEqual(entries[conflict]["sha256"], entries[report["conflictOriginal"]]["sha256"])
