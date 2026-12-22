"""Tests for the browser-only Lifelog viewer (site/lifelog) and its made-up demo data (site/demo)."""

import contextlib
import datetime as dt
import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT), str(ROOT / "tests")]
import api_export  # noqa: E402
import archive_verify  # noqa: E402
import lifelog_fixtures as fixtures  # noqa: E402

SITE = ROOT / "site"
VIEWER, DEMO = SITE / "lifelog", SITE / "demo"
ARCHIVE = DEMO / "archive"
SCRIPTS = sorted(VIEWER.glob("*.js")) + sorted(DEMO.glob("*.js"))
NODE = shutil.which("node")


def csp(connect):
    return ("default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src blob:; "
            f"connect-src {connect}; form-action 'none'; base-uri 'none'; "
            "require-trusted-types-for 'script'; trusted-types 'none'")


class DemoData(unittest.TestCase):
    def test_the_script_still_writes_these_bytes(self):
        spec = importlib.util.spec_from_file_location("make_demo", DEMO / "make_demo.py")
        make_demo = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(make_demo)
        committed = {p.relative_to(ARCHIVE).as_posix(): p.read_bytes() for p in ARCHIVE.rglob("*") if p.is_file()}
        self.assertEqual(make_demo.build(), committed)
        self.assertEqual(json.loads((DEMO / "files.json").read_text()), sorted(committed))

    def test_it_is_a_valid_export(self):
        """Each file is listed, with the right size and fingerprint, in the records api_export.py defines."""
        listed = set()
        for marker in ARCHIVE.glob("lifelogs/*/_complete.json"):
            record = json.loads(marker.read_text(encoding="utf-8"))
            self.assertEqual(record["day"], marker.parent.name)
            count = 0
            for number, page in enumerate(record["pages"], 1):
                self.assertEqual(page["file"], f"page-{number:04d}.json")
                data = (marker.parent / page["file"]).read_bytes()
                self.assertEqual(hashlib.sha256(data).hexdigest(), page["sha256"])
                count += len(json.loads(data)["data"]["lifelogs"])
                listed.add(marker.parent / page["file"])
            self.assertEqual(count, record["lifelogs"])
            listed.add(marker)
        for ledger in ARCHIVE.glob("audio/*/_windows.jsonl"):
            records = api_export.read_lines(ledger)
            self.assertEqual(len(records), 12)
            for record in records:
                self.assertEqual(record["end_ms"] - record["start_ms"], api_export.MAX_WINDOW_MS)
                if record["status"] == "saved":
                    data = (ledger.parent / record["file"]).read_bytes()
                    self.assertEqual((len(data), hashlib.sha256(data).hexdigest()), (record["bytes"], record["sha256"]))
                    listed.add(ledger.parent / record["file"])
            listed.add(ledger)
        self.assertEqual(listed, {p for p in ARCHIVE.rglob("*") if p.is_file()})

    def test_archive_verify_passes_it(self):
        with tempfile.TemporaryDirectory() as out, contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            # Decodes the sound as well when ffmpeg is installed, as it is in CI.
            self.assertEqual(archive_verify.main(["scan", str(ARCHIVE), "--out", out, "--python-crc"]), 0)

    def test_two_days_one_with_a_private_stretch_and_no_words_in_it(self):
        days = sorted(p.name for p in (ARCHIVE / "lifelogs").iterdir())
        self.assertEqual(len(days), 2)
        stretches = []
        for day in days:
            record = json.loads((ARCHIVE / "lifelogs" / day / "_complete.json").read_text())
            stretches += [tuple(dt.datetime.fromisoformat(s[k]) for k in ("startTime", "endTime"))
                          for s in record.get("withheld", [])]
        self.assertEqual(len(stretches), 1)
        (start, end), = stretches
        for page in ARCHIVE.glob("lifelogs/*/page-*.json"):
            for log in json.loads(page.read_text(encoding="utf-8"))["data"]["lifelogs"]:
                a, b = (dt.datetime.fromisoformat(log[k]) for k in ("startTime", "endTime"))
                self.assertFalse(a < end and b > start, log["title"])
        for ledger in ARCHIVE.glob("audio/*/_windows.jsonl"):
            for record in api_export.read_lines(ledger):
                if record["status"] == "saved":
                    self.assertFalse(record["start_ms"] < end.timestamp() * 1000
                                     and record["end_ms"] > start.timestamp() * 1000)

    def test_it_is_small(self):
        self.assertLess(sum(p.stat().st_size for p in ARCHIVE.rglob("*") if p.is_file()), 300_000)


class Page(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.tags = []
        self.inline = ""
        self._raw = False
        self.feed(path.read_text(encoding="utf-8"))

    def handle_starttag(self, tag, attrs):
        self.tags.append((tag, dict(attrs)))
        self._raw = tag in ("script", "style")

    def handle_endtag(self, tag):
        self._raw = False

    def handle_data(self, data):
        if self._raw:
            self.inline += data.strip()


class StaticChecks(unittest.TestCase):
    PAGES = {VIEWER / "index.html": "'none'", DEMO / "index.html": "'self'"}

    def test_the_policy_is_strict_and_comes_first(self):
        for path, connect in self.PAGES.items():
            with self.subTest(path.parent.name):
                tags = Page(path).tags
                policies = [i for i, (tag, a) in enumerate(tags)
                            if tag == "meta" and a.get("http-equiv", "").lower() == "content-security-policy"]
                self.assertEqual(len(policies), 1)
                self.assertEqual(tags[policies[0]][1]["content"], csp(connect))
                loads = [i for i, (tag, _) in enumerate(tags) if tag in ("link", "script", "img", "style", "audio")]
                self.assertLess(policies[0], min(loads))

    def test_the_pages_load_only_their_own_files_and_have_nothing_inline(self):
        for path in self.PAGES:
            with self.subTest(path.parent.name):
                page = Page(path)
                self.assertEqual(page.inline, "")
                for tag, attrs in page.tags:
                    self.assertFalse([a for a in attrs if a.startswith("on") or a in ("style", "srcdoc")], tag)
                    self.assertNotIn(tag, ("iframe", "object", "embed", "form", "base", "style"))
                    source = attrs.get("src") or (attrs.get("href") if tag == "link" else None)
                    if source:
                        self.assertNotRegex(source, r"^(\w+:|//)")
                    if tag == "script":
                        self.assertIn("defer", attrs)
        # A person's own files are never opened on the page that is allowed to make requests.
        self.assertNotIn("folder", [a.get("id") for _, a in Page(DEMO / "index.html").tags])

    def test_no_script_can_turn_text_into_code_or_store_or_send_it(self):
        never = {
            "HTML from text": r"innerHTML|outerHTML|insertAdjacentHTML|createContextualFragment|DOMParser|srcdoc|setHTML"
                              r"|parseHTMLUnsafe|document\s*\.\s*write|trustedTypes",
            "code from text": r"\beval\b|\bFunction\s*\(|\bimport\s*\(|setTimeout\s*\(\s*[\"'`]|setInterval|importScripts",
            "storage": r"localStorage|sessionStorage|indexedDB|\.cookie|serviceWorker|\bcaches\b|showSaveFilePicker"
                       r"|navigator\s*\.\s*storage",
            "requests": r"XMLHttpRequest|WebSocket|WebTransport|EventSource|sendBeacon|RTCPeerConnection|\bWorker\b"
                        r"|window\s*\.\s*open|\blocation\b|history\s*\.",
        }
        self.assertEqual([p.name for p in SCRIPTS], ["export.js", "view.js", "demo.js"])
        for path in SCRIPTS:
            # Whole-line comments may talk about these. Code may not use them.
            code = re.sub(r"(?m)^\s*//.*$", "", path.read_text(encoding="utf-8"))
            for what, pattern in never.items():
                with self.subTest(path.name, what=what):
                    self.assertIsNone(re.search(pattern, code))
            with self.subTest(path.name, what="fetch"):
                self.assertEqual(len(re.findall(r"\bfetch\b", code)), 1 if path.name == "demo.js" else 0)
            with self.subTest(path.name, what="attributes"):
                # The one place an attribute is set. Its names are literals passed to el(), never an export's.
                self.assertLessEqual(code.count("setAttribute"), 2 if path.name == "view.js" else 0)
                self.assertNotRegex(code, r"\b(href|srcset|action|formaction)\b")
                self.assertEqual(re.findall(r"\.src\s*=\s*(.+)", code),
                                 ["playing.url;"] if path.name == "view.js" else [])

    def test_the_build_publishes_the_viewer_and_every_link_works(self):
        shell = shutil.which("sh")
        if not shell:
            self.skipTest("needs a POSIX shell")
        with tempfile.TemporaryDirectory() as folder:
            copy = Path(folder)
            shutil.copytree(SITE, copy / "site")
            shutil.copytree(ROOT / "docs" / "brand", copy / "docs" / "brand")
            subprocess.run([shell, "site/build.sh"], cwd=copy, check=True, capture_output=True,
                           env={**os.environ, "GITHUB_SHA": "0123456789abcdef"})
            built = copy / "_site"
            for page in built.rglob("*.html"):
                for tag, attrs in Page(page).tags:
                    link = attrs.get("href") or attrs.get("src")
                    if link and not re.match(r"https://|#", link):
                        self.assertTrue((page.parent / link).is_file(), f"{page.name}: {link}")
            for path in json.loads((built / "demo/files.json").read_text()):
                self.assertEqual((built / "demo/archive" / path).read_bytes(), (ARCHIVE / path).read_bytes())
            self.assertFalse(list(built.rglob("*.py")) + list(built.rglob("*.md")))


@unittest.skipUnless(NODE or os.environ.get("GITHUB_ACTIONS"), "needs Node to run the viewer's own page script")
class PageScript(unittest.TestCase):
    """Runs site/lifelog/view.js over a stand-in for the page. Only a browser can test how it looks."""

    def test_a_recording_that_fails_does_not_break_the_one_before_it(self):
        done = subprocess.run([NODE, str(ROOT / "tests/play_export.cjs")], capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(done.returncode, 0, done.stderr)
        steps = json.loads(done.stdout)
        self.assertIn("Still checking", steps["checking"])
        self.assertIn("2 files checked, and each matches", steps["checked"])
        for failure, words in (("altered", "doesn't match its fingerprint"), ("unread", "couldn't be read")):
            with self.subTest(failure):
                step = steps[failure]
                self.assertEqual(step["first"], {"src": "blob:1", "playing": True, "revoked": []})
                self.assertIn(words, step["message"])
                self.assertEqual(step["failed"], {"src": "", "playing": False, "revoked": ["blob:1"]})
                self.assertEqual(step["again"], {"src": "blob:2", "playing": True, "revoked": ["blob:1"]})


@unittest.skipUnless(NODE or os.environ.get("GITHUB_ACTIONS"), "needs Node to run the viewer's own reader")
class Reader(unittest.TestCase):
    """Runs site/lifelog/export.js itself, over the demo and over exports made to trip it."""

    @classmethod
    def setUpClass(cls):
        folder = tempfile.TemporaryDirectory()
        cls.addClassCleanup(folder.cleanup)
        root = Path(folder.name)
        for name, make in fixtures.ALL.items():
            make(root / name)
        (root / "empty").mkdir()
        (root / "empty" / "holiday.txt").write_text("x")
        names = [*fixtures.ALL, "empty"]
        words = ["needle", "SECRET", "HIDDEN", "public", "ridge hawks", "Odette telescope", "(", ".*", "seed library", "hello", "trap"]
        done = subprocess.run([NODE, str(ROOT / "tests/read_export.cjs"), str(ARCHIVE), *(str(root / n) for n in names)],
                              input=json.dumps({"search": words}), capture_output=True, text=True, encoding="utf-8")
        if done.returncode:
            raise AssertionError(done.stderr)
        cls.output = json.loads(done.stdout)
        cls.read = dict(zip(["demo", *names], cls.output["results"]))

    def titles(self, name):
        return [talk["title"] for day in self.read[name]["days"] for talk in day["talks"]]

    def test_the_demo_checks_out(self):
        demo = self.read["demo"]
        self.assertEqual(set(demo["report"].values()), {"ok", "record"})
        self.assertEqual(set(demo["before"].values()), {"ok", "record", "waiting"})
        self.assertEqual([len(day["talks"]) for day in demo["days"]], [4, 3])
        self.assertEqual([len(day["withheld"]) for day in demo["days"]], [0, 1])
        self.assertTrue(all(sound["bytes"].startswith("OggS") for sound in demo["sounds"]))
        # Every word, in any order, in the same line or title.
        self.assertEqual(demo["search"]["ridge hawks"]["titles"], ["Hawks from the ridge"])
        self.assertEqual(demo["search"]["Odette telescope"]["total"], 0)
        self.assertEqual(demo["search"]["seed library"]["titles"], ["Sorting the seed library"])
        self.assertEqual([len(s["bins"]) for s in demo["speech"]], [288, 288])

    def test_altered_missing_and_extra_files_are_all_flagged_and_unused(self):
        tampered = self.read["tampered"]
        report = tampered["report"]
        self.assertEqual({path: state for path, state in report.items() if state not in ("ok", "record")}, {
            "lifelogs/2026-10-03/page-0001.json": "altered",
            "audio/2026-10-04/1000-1200.ogg": "altered",
            "audio/2026-10-04/1600-1800.ogg": "missing",
            "lifelogs/2026-10-04/page-0002.json": "extra"})
        self.assertEqual([len(day["talks"]) for day in tampered["days"]], [0, 3])
        self.assertEqual(sum(sound["bytes"] is None for sound in tampered["sounds"]), 1)     # the missing one has no window
        self.assertEqual(tampered["search"]["seed library"]["total"], 0)

    def test_nothing_private_survives_reading(self):
        private = self.read["private"]
        self.assertEqual(self.titles("private"), ["Ends as it starts", "Open"])
        self.assertNotIn("SECRET", json.dumps(private["days"]))
        self.assertEqual(private["search"]["SECRET"]["total"], 0)
        self.assertEqual(private["search"]["public"]["total"], 2)
        self.assertEqual([(s["withheld"], s["bytes"]) for s in private["sounds"]], [(True, None), (False, "OggS open")])

    def test_markup_stays_text(self):
        hostile = self.read["hostile"]
        for payload in fixtures.PAYLOADS:
            self.assertIn(payload, self.titles("hostile"))
        self.assertEqual(hostile["search"]["needle"]["total"], 2 * len(fixtures.PAYLOADS))
        self.assertGreater(list(hostile["report"].values()).count("extra"), 1)      # the files with odd names
        self.assertFalse(self.output["polluted"])
        self.assertNotIn("<", hostile["days"][0]["zone"])
        self.assertEqual(hostile["search"]["("]["pattern"], r"\(")
        self.assertEqual(hostile["search"][".*"]["total"], 0)

    def test_an_unfinished_day_is_shown_as_not_checked(self):
        day = f"lifelogs/{fixtures.DAY}/"
        unfinished = self.read["unfinished"]
        report = unfinished["report"]
        self.assertEqual(report[day + "page-0001.json"], "unlisted")
        self.assertEqual(report[day + "_complete.json"], "absent")
        self.assertEqual(report[f"audio/{fixtures.DAY}/_windows.jsonl"], "unread")       # its last line is torn
        self.assertEqual(report[day + "page-0002.json"], "missing")
        self.assertEqual(report[day + "page-0004.json.part"], "extra")
        self.assertNotIn(day + ".DS_Store", report)
        self.assertEqual(self.titles("unfinished"), ["Morning, again"])   # the same entry, updated
        self.assertFalse(unfinished["days"][0]["talks"][0]["checked"])
        self.assertEqual([s["bytes"] for s in unfinished["sounds"]], ["OggS new copy"])
        self.assertEqual(len(unfinished["days"][0]["notes"]), 3)

    def test_a_damaged_record_hides_its_day(self):
        damaged = self.read["damaged"]
        states = [damaged["report"][f"lifelogs/{day}/_complete.json"] for day in ("2026-10-03", "2026-10-05", "2026-10-06")]
        self.assertEqual(states, ["altered"] * 3)
        self.assertEqual(self.titles("damaged"), ["Count is wrong"])
        self.assertEqual(damaged["search"]["HIDDEN"]["total"], 0)

    def test_a_recording_its_list_disagrees_about_never_plays(self):
        conflicts = self.read["conflicts"]
        folder = f"audio/{fixtures.DAY}/"
        self.assertEqual({path[len(folder):]: state for path, state in conflicts["report"].items() if path.startswith(folder)}, {
            "_windows.jsonl": "unread", "0800-1000.ogg": "unread", "1000-1200.ogg": "unread", "1200-1400.ogg": "unread",
            "1400-1600.ogg": "ok", "1600-1800.ogg": "unread", "1800-2000.ogg": "unread", "2000-2200.ogg": "unread"})
        self.assertEqual([(s["start"], s["bytes"]) for s in conflicts["sounds"]], [(fixtures.at(14), "OggS sound at 14")])

    def test_private_times_that_cannot_all_be_read_withhold_the_day(self):
        half = self.read["half_private"]
        self.assertEqual(self.titles("half_private"), ["Next day"])
        self.assertNotIn("SECRET", json.dumps(half["days"]))
        self.assertEqual(half["search"]["SECRET"]["total"], 0)
        # The day's own recordings, one filed under the next day, and one under a readable Private time.
        self.assertEqual([(s["withheld"], s["bytes"]) for s in half["sounds"]],
                         [(True, None)] * 3 + [(False, "OggS open"), (True, None)])
        self.assertEqual(half["report"][f"lifelogs/{fixtures.DAY}/_complete.json"], "altered")
        first, second, third, _ = half["days"]
        self.assertEqual(len(first["withheld"]), 1)                 # the time that can be read is still shown as Private
        self.assertIn("can't be read", first["notes"][0])
        self.assertIn("runs into a day", second["notes"][0])
        self.assertIn("Nothing from this day is shown, searched or played.", third["notes"][0])

    def test_days_start_and_end_when_they_really_do(self):
        self.assertEqual(self.output["days"], {
            "2026-10-03 Asia/Kolkata": ["2026-10-02T18:30", 24, 288],
            "2026-10-03 Pacific/Kiritimati": ["2026-10-02T10:00", 24, 288],
            "2026-03-08 America/Chicago": ["2026-03-08T06:00", 23, 276],
            "2026-11-01 America/Chicago": ["2026-11-01T05:00", 25, 300],
            "2026-09-05 America/Santiago": ["2026-09-05T04:00", 24, 288],
            "2026-09-06 America/Santiago": ["2026-09-06T04:00", 23, 276],     # no midnight; the day starts at 1 am
            "2026-09-07 America/Santiago": ["2026-09-07T03:00", 24, 288],
            "2026-04-04 America/Santiago": ["2026-04-04T03:00", 25, 300],
            "2026-04-05 America/Santiago": ["2026-04-05T04:00", 24, 288],
            "2026-11-01 America/Havana": ["2026-11-01T04:00", 25, 300]})      # midnight happens twice

    def test_a_withheld_day_ends_where_its_neighbour_begins(self):
        skipped = self.read["skipped_midnight"]
        self.assertEqual(self.titles("skipped_midnight"), ["Late evening"])
        self.assertEqual([(s["withheld"], s["bytes"]) for s in skipped["sounds"]],
                         [(False, "OggS evening"), (True, None)])

    def test_values_of_the_wrong_type_cost_only_themselves(self):
        odd = self.read["odd_types"]
        self.assertEqual(self.titles("odd_types"), ["", "Markdown"])
        self.assertEqual([entry["text"] for entry in odd["days"][0]["talks"][0]["lines"]],
                         [f"after a trap {fixtures.PAYLOADS[1]}", "children", "odd speaker", "odd time"])
        for day in range(10, 14):
            self.assertEqual(odd["report"][f"lifelogs/2026-10-{day}/page-0001.json"], "unread")
        self.assertEqual(odd["report"][f"audio/{fixtures.DAY}/_windows.jsonl"], "missing")
        self.assertEqual(odd["report"][f"audio/{fixtures.DAY}/0800-1000.ogg"], "extra")
        self.assertNotIn("SECRET", json.dumps(odd["days"]))
        self.assertEqual([(s["withheld"], s["bytes"]) for s in odd["sounds"]], [(True, None)])

    def test_search_pauses_and_can_be_stopped(self):
        self.assertIsNone(self.output["stopped"])
        self.assertGreater(self.output["paused"], 20)
        self.assertEqual(self.output["paused"], self.output["straight"])

    def test_a_folder_that_is_not_an_export_is_refused(self):
        self.assertTrue(self.read["empty"]["expected"])


if __name__ == "__main__":
    unittest.main()
