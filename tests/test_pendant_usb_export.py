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

import pytest

REPO = Path(__file__).resolve().parents[1]
SWIFT_EXPORT = os.environ.get("PENDANT_USB_TEST_EXPORT")
SESSION_EXPORT = os.environ.get("PENDANT_REPLAY_EXPORT")


def required_export(value, variable, *, directory=False):
    if not value and os.environ.get("CI", "").lower() != "true":
        raise unittest.SkipTest(f"set {variable} to the output of the Swift export test")
    path = Path(value) if value else None
    if path is None or not (path.is_dir() if directory else path.is_file()):
        raise AssertionError(f"missing Swift export: {variable}={value!r}")
    return path


def scan(source: Path, report: Path) -> tuple[int, dict]:
    result = subprocess.run(
        [sys.executable, str(REPO / "archive_verify.py"), "scan", str(source),
         "--out", str(report), "--no-decode"],
        capture_output=True, text=True,
    )
    if not (report / "manifest.json").exists():
        raise AssertionError(result.stdout + result.stderr)
    manifest = json.loads((report / "manifest.json").read_text(encoding="utf-8"))
    label = {0: "PASS", 1: "FAIL", 3: "NOT CLEAN"}.get(result.returncode)
    assert label is not None and result.stdout.startswith(label + ":"), result.stdout + result.stderr
    assert manifest["result"].startswith(label + ":")
    return result.returncode, {entry["path"]: entry for entry in manifest["files"]}


PAGE = "2026-01-01/synthetic-scope/0.page"


@pytest.mark.parametrize(("document", "error"), [
    (b"{", "invalid JSON"),
    (b"[]", "nonempty files array"),
    (b'{"files":[]}', "nonempty files array"),
    (b'{"files":{}}', "nonempty files array"),
    (b'{"files":[1]}', "invalid raw manifest path"),
    (json.dumps({"files": [{"path": PAGE, "sha256": "x" * 64}]}).encode(), "invalid SHA-256"),
])
def test_invalid_raw_manifest(tmp_path, document, error):
    export = tmp_path / "export"
    export.mkdir()
    (export / "raw-manifest.json").write_bytes(document)
    status, entries = scan(export, tmp_path / "report")
    assert status == 1
    assert any(error in e for e in entries["raw-manifest.json"]["errors"])


def test_non_page_file_in_raw_requires_a_manifest(tmp_path):
    export = tmp_path / "export"
    raw = export / "raw"
    raw.mkdir(parents=True)
    (raw / "lost.tmp").write_bytes(b"synthetic")
    status, entries = scan(export, tmp_path / "report")
    assert status == 1 and "missing raw-manifest.json" in entries["raw/lost.tmp"]["errors"][0]


def test_raw_scan_rejects_links_without_following_them(tmp_path):
    export = tmp_path / "export"
    raw = export / "raw"
    raw.mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "hidden.page").write_bytes(b"synthetic")
    if sys.platform == "win32":
        # Creating a file symlink requires a system privilege on some Windows hosts.
        import _winapi
        _winapi.CreateJunction(str(outside), str(raw / "redirect"))
    else:
        (raw / "redirect").symlink_to(outside, target_is_directory=True)
        (export / "raw-manifest.json").symlink_to(outside / "hidden.page")
        (raw / "linked.page").symlink_to(outside / "hidden.page")
    status, entries = scan(export, tmp_path / "report")
    assert status == 1
    assert "symbolic link" in entries["raw/redirect"]["errors"][0]
    assert "raw/redirect/hidden.page" not in entries
    if sys.platform != "win32":
        for path in ("raw/linked.page", "raw-manifest.json"):
            assert "symbolic link" in entries[path]["errors"][0]


def test_keeper_evidence_only_export_with_empty_raw_manifest(tmp_path):
    export = tmp_path / "export"
    digest = hashlib.sha256(b"synthetic").hexdigest()
    contents = {"raw-manifest.json": b'{"files":[]}', "ledger/ledger.jsonl": b"",
                f"evidence/conflicts/7-{digest}.page": b"synthetic"}
    files = []
    for name, data in contents.items():
        path = export / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        files.append({"path": name, "sha256": hashlib.sha256(data).hexdigest()})
    (export / "export-manifest.json").write_text(json.dumps({"files": files, "evidenceOnly": True}))
    assert scan(export, tmp_path / "report")[0] == 3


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


class PendantUSBExportRoundTripTest(unittest.TestCase):
    def test_swift_usb_export_passes_archive_scan(self):
        with tempfile.TemporaryDirectory() as folder:
            export = required_export(SWIFT_EXPORT, "PENDANT_USB_TEST_EXPORT", directory=True)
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


class SyncEverythingRoundTripTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = required_export(SESSION_EXPORT, "PENDANT_REPLAY_EXPORT")
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        cls.export = Path(folder.name) / "export"
        with tarfile.open(path) as archive:
            if not all(item.isdir() or item.isfile() for item in archive):
                raise AssertionError("unexpected member type in replay export")
            archive.extractall(cls.export, filter="data")

    def test_scan_accounts_for_both_sessions_and_their_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            export = self.export
            status, entries = scan(export, Path(folder) / "verification")
            self.assertEqual(status, 3)
            self.assertEqual({p: e["errors"] for p, e in entries.items() if e["errors"]}, {})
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
            self.assertEqual({p for p in entries if p.startswith("evidence/unverified/")}, {evidence})
            self.assertIn(entries[evidence]["sha256"], evidence)
            self.assertNotEqual(entries[evidence]["sha256"], truncated["sourceSHA256"])
            conflict = report["conflictEvidence"]
            self.assertEqual({p for p in entries if p.startswith("evidence/quarantine/")}, {conflict})
            self.assertIn(report["conflictOriginal"], committed)
            self.assertNotEqual(entries[conflict]["sha256"], entries[report["conflictOriginal"]]["sha256"])
            stored_conflict, = [p for p in entries if p.startswith("evidence/conflicts/")]
            self.assertEqual(entries[stored_conflict]["sha256"], entries[conflict]["sha256"])
            ledger = [json.loads(row) for row in (export / "ledger/ledger.jsonl").read_bytes().splitlines()]
            self.assertEqual([row["rawPath"] for row in ledger], sorted(committed))
            self.assertTrue(all(row["sha256"] == entries[row["rawPath"]]["sha256"] for row in ledger))

    def test_changed_or_deleted_evidence_cannot_be_blessed_by_a_rebuilt_export_manifest(self):
        manifest = self.export / "export-manifest.json"
        original = manifest.read_bytes()
        for folder in ("unverified", "quarantine", "conflicts"):
            item, = (self.export / "evidence" / folder).glob("*.page")
            relative = item.relative_to(self.export).as_posix()
            captured = item.read_bytes()
            for delete in (False, True):
                with self.subTest(folder=folder, delete=delete), tempfile.TemporaryDirectory() as out:
                    inventory = json.loads(original)
                    row, = [r for r in inventory["files"] if r["path"] == relative]
                    try:
                        if delete:
                            item.unlink()
                            inventory["files"].remove(row)
                        else:
                            item.write_bytes(captured + b"!")
                            row["sha256"] = hashlib.sha256(item.read_bytes()).hexdigest()
                        manifest.write_text(json.dumps(inventory), encoding="utf-8")
                        status, entries = scan(self.export, Path(out))
                        self.assertEqual(status, 1)
                        self.assertTrue(entries["report.json" if delete else relative]["errors"])
                    finally:
                        manifest.write_bytes(original)
                        item.write_bytes(captured)

    def test_wiped_report_fails_even_with_rebuilt_manifest(self):
        report = self.export / "report.json"
        manifest = self.export / "export-manifest.json"
        original, original_inventory = report.read_bytes(), manifest.read_bytes()
        try:
            report.write_bytes(b"{}")
            inventory = json.loads(original_inventory)
            row, = [r for r in inventory["files"] if r["path"] == "report.json"]
            row["sha256"] = hashlib.sha256(report.read_bytes()).hexdigest()
            manifest.write_text(json.dumps(inventory), encoding="utf-8")
            with tempfile.TemporaryDirectory() as out:
                status, entries = scan(self.export, Path(out))
                self.assertEqual(status, 1)
                self.assertTrue(entries["report.json"]["errors"])
        finally:
            manifest.write_bytes(original_inventory)
            report.write_bytes(original)

    def test_missing_evidence_is_detected_by_the_original_export_inventory(self):
        item, = (self.export / "evidence" / "unverified").glob("*.page")
        captured = item.read_bytes()
        try:
            item.unlink()
            with tempfile.TemporaryDirectory() as out:
                status, entries = scan(self.export, Path(out))
                self.assertEqual(status, 1)
                self.assertIn("complete file inventory", entries["export-manifest.json"]["errors"][0])
        finally:
            item.write_bytes(captured)
