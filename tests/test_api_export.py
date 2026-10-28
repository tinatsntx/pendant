"""Tests for api_export against a local fake API server. No real account,
key or recording is used: the key is a dummy string and audio is fake bytes."""

import datetime as dt
import io
import json
import re
import shutil
import sys
import tempfile
import threading
import unittest
import urllib.parse
from contextlib import redirect_stderr, redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import api_export as ax  # noqa: E402

DUMMY_KEY = "test-key-not-real"
DAY1, DAY2 = dt.date(2026, 10, 1), dt.date(2026, 10, 2)


class FakeApi(BaseHTTPRequestHandler):
    log: list = []
    rate_limit_once = True
    audio_windows_with_sound: set = set()

    def log_message(self, *args):
        pass

    def _send(self, code, body: bytes, ctype="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        FakeApi.log.append(("GET", url.path, q, self.headers.get("X-API-Key")))
        if self.headers.get("X-API-Key") != DUMMY_KEY:
            return self._send(401, b'{"error":"Unauthorized"}')
        if url.path == "/v1/lifelogs":
            if q.get("cursor") == "page2":
                body = {"data": {"lifelogs": [
                    {"id": "c", "startTime": "2026-10-01T15:00:00-05:00",
                     "endTime": "2026-10-01T15:05:00-05:00"}]},
                    "meta": {"lifelogs": {"nextCursor": None, "count": 1}}}
            elif q.get("date") == "2026-10-01":
                body = {"data": {"lifelogs": [
                    {"id": "a", "startTime": "2026-10-01T09:00:00-05:00",
                     "endTime": "2026-10-01T09:30:00-05:00"},
                    {"id": "b", "startTime": "2026-10-01T11:00:00-05:00",
                     "endTime": "2026-10-01T11:10:00-05:00"}]},
                    "meta": {"lifelogs": {"nextCursor": "page2", "count": 2}}}
            else:
                body = {"data": {"lifelogs": []}, "meta": {"lifelogs": {"nextCursor": None, "count": 0}}}
            return self._send(200, json.dumps(body).encode())
        if url.path == "/v1/download-audio":
            if FakeApi.rate_limit_once:
                FakeApi.rate_limit_once = False
                return self._send(429, b'{"error":"API key is rate limited","retryAfter":"1"}')
            start, end = int(q["startMs"]), int(q["endMs"])
            assert end - start <= ax.MAX_WINDOW_MS
            if start in FakeApi.audio_windows_with_sound:
                return self._send(200, b"OggS-fake-audio-" + q["startMs"].encode(), "audio/ogg")
            return self._send(404, b'{"error":"No audio available"}')
        return self._send(404, b'{"error":"unknown path"}')

    def do_DELETE(self):  # pragma: no cover - must never be reached
        FakeApi.log.append(("DELETE", self.path, {}, None))
        self._send(500, b"")

    do_POST = do_PUT = do_PATCH = do_DELETE


class ApiExportTest(unittest.TestCase):
    def setUp(self):
        FakeApi.log = []
        FakeApi.rate_limit_once = True
        first = ax.audio_windows(DAY1)
        FakeApi.audio_windows_with_sound = {first[4][0], first[5][0]}  # 08:00 and 10:00
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), FakeApi)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.tmp = Path(tempfile.mkdtemp())
        self.out = self.tmp / "api-export"
        self.sleeps = []
        self._env = dict(ax.os.environ)
        ax.os.environ["LIMITLESS_API_KEY"] = DUMMY_KEY

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        ax.os.environ.clear()
        ax.os.environ.update(self._env)
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_export(self, *extra, now=None):
        now = now if now is not None else ax.local_midnight_ms(DAY2 + dt.timedelta(days=3))
        argv = ["--from", str(DAY1), "--to", str(DAY2), "--timezone", "America/Chicago",
                "--out", str(self.out), "--base-url", self.base, *extra]
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            status = ax.main(argv, sleep=self.sleeps.append, now_ms=now)
        return status, out.getvalue() + err.getvalue()

    def test_full_export(self):
        status, output = self.run_export()
        self.assertEqual(status, 0, output)
        # Only GETs, only to the two allowlisted paths, always with the key header.
        self.assertTrue(all(m == "GET" for m, *_ in FakeApi.log))
        self.assertEqual({p for _, p, *_ in FakeApi.log}, ax.ALLOWED_PATHS)
        # Lifelog pagination followed; raw pages saved; past day marked complete.
        day1 = self.out / "lifelogs" / "2026-10-01"
        self.assertEqual(sorted(p.name for p in day1.iterdir()),
                         ["_complete.json", "page-0001.json", "page-0002.json"])
        self.assertEqual(json.loads((day1 / "_complete.json").read_text())["lifelogs"], 3)
        # Audio: 12 windows a day, none longer than 2 h; two had sound.
        saved = sorted((self.out / "audio" / "2026-10-01").glob("*.ogg"))
        self.assertEqual([p.name for p in saved], ["0800-1000.ogg", "1000-1200.ogg"])
        ledger = ax.read_lines(self.out / "audio" / "2026-10-01" / "_windows.jsonl")
        self.assertEqual(len(ledger), 12)
        self.assertEqual(sum(r["status"] == "empty" for r in ledger), 10)
        # The 429 was honoured with its retryAfter value.
        self.assertIn(1.0, self.sleeps)
        # No leftover temporary files, and the key never reaches disk or output.
        self.assertFalse(list(self.out.rglob("*.part")))
        for p in self.out.rglob("*"):
            if p.is_file():
                self.assertNotIn(DUMMY_KEY.encode(), p.read_bytes())
        self.assertNotIn(DUMMY_KEY, output)

    def test_resume_makes_no_repeat_requests(self):
        self.run_export()
        FakeApi.log = []
        status, _ = self.run_export()
        self.assertEqual(status, 0)
        self.assertEqual(FakeApi.log, [])

    def test_recheck_empty_keeps_existing_files(self):
        self.run_export()
        saved = self.out / "audio" / "2026-10-01" / "0800-1000.ogg"
        original = saved.read_bytes()
        FakeApi.log = []
        FakeApi.audio_windows_with_sound.add(ax.audio_windows(DAY1)[0][0])  # late sync
        self.run_export("--recheck-empty", "--what", "audio")
        self.assertTrue((self.out / "audio" / "2026-10-01" / "0000-0200.ogg").exists())
        self.assertEqual(saved.read_bytes(), original)
        # Saved windows are not requested again; the 22 empty ones (10 + 12) are.
        self.assertEqual(len(FakeApi.log), 22)

    def test_recent_windows_wait_to_settle(self):
        now = ax.audio_windows(DAY2)[6][1]  # 14:00 on day 2
        status, output = self.run_export("--what", "audio", now=now)
        self.assertEqual(status, 0)
        # Only windows that ended by 14:00 on day 1 (24 h earlier) are fetched.
        day1 = ax.read_lines(self.out / "audio" / "2026-10-01" / "_windows.jsonl")
        self.assertEqual(len(day1), 7)
        self.assertFalse((self.out / "audio" / "2026-10-02").exists())
        self.assertIn("17 window(s) left for a later run", output)

    def test_bad_key_stops_without_retrying(self):
        ax.os.environ["LIMITLESS_API_KEY"] = "wrong"
        status, output = self.run_export()
        self.assertEqual(status, 1)
        self.assertIn("rejected", output)
        self.assertEqual(len(FakeApi.log), 1)

    def test_missing_key_is_refused(self):
        del ax.os.environ["LIMITLESS_API_KEY"]
        status, _ = self.run_export()
        self.assertEqual(status, 2)
        self.assertEqual(FakeApi.log, [])

    def test_client_refuses_other_paths(self):
        client = ax.Client(self.base, DUMMY_KEY, sleep=lambda s: None)
        with self.assertRaises(ValueError):
            client.get("/v1/lifelogs/abc", {})
        self.assertEqual(FakeApi.log, [])
        self.assertNotIn(DUMMY_KEY, repr(client))

    def test_source_only_builds_get_requests(self):
        source = Path(ax.__file__).read_text(encoding="utf-8")
        methods = re.findall(r'method\s*=\s*"(\w+)"', source)
        self.assertEqual(methods, ["GET"])


if __name__ == "__main__":
    unittest.main()
