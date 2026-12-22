"""Synthetic export folders for the Lifelog viewer tests, laid out as api_export.py writes them.

    python tests/lifelog_fixtures.py OUT    writes them all, to open in a browser by hand
"""

import datetime as dt
import hashlib
import json
import shutil
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEMO = ROOT / "site" / "demo" / "archive"
DAY = "2026-10-03"

PAYLOADS = [
    "<script>window.pwned=1</script>",
    "<img src=x onerror=window.pwned=1>",
    "javascript:window.pwned=1",
    "</p></details><svg/onload=window.pwned=1>",
    "\"><iframe srcdoc='<script>parent.pwned=1</script>'></iframe>",
    "<a href=\"javascript:window.pwned=1\">click</a>",
    "${window.pwned=1} {{constructor.constructor('window.pwned=1')()}}",
    "&lt;b&gt;not bold&lt;/b&gt;",
]


def line(text, at="09:00:00", speaker=None, **extra):
    return {"type": "blockquote", "content": text, "startTime": f"{DAY}T{at}-05:00",
            "endTime": f"{DAY}T{at}-05:00", **({"speakerName": speaker} if speaker else {}), **extra}


def talk(id_, title, contents, start="09:00:00", end="09:10:00", **extra):
    return {"id": id_, "title": title, "startTime": f"{DAY}T{start}-05:00", "endTime": f"{DAY}T{end}-05:00",
            "contents": contents, **extra}


def write_day(root, pages, day=DAY, complete=True, count=None, **marker):
    folder = root / "lifelogs" / day
    folder.mkdir(parents=True, exist_ok=True)
    listed = []
    for number, talks in enumerate(pages, 1):
        cursor = f"cursor-{number + 1}" if number < len(pages) else None
        data = json.dumps({"data": {"lifelogs": talks}, "meta": {"lifelogs": {"nextCursor": cursor}}}).encode()
        name = f"page-{number:04d}.json"
        (folder / name).write_bytes(data)
        listed.append({"file": name, "sha256": hashlib.sha256(data).hexdigest()})
    if complete:
        (folder / "_complete.json").write_text(json.dumps({
            "day": day, "lifelogs": sum(map(len, pages)) if count is None else count, "pages": listed,
            "timezone": "America/Chicago", **marker}), encoding="utf-8")


def at(hour, day=DAY):
    """Milliseconds of an hour of the day in Chicago."""
    start = dt.datetime.fromisoformat(f"{day}T00:00:00-05:00")
    return int((start + dt.timedelta(hours=hour)).timestamp() * 1000)


def write_rows(root, rows, day=DAY):
    """Lines of a day's list of recordings, as given."""
    folder = root / "audio" / day
    folder.mkdir(parents=True, exist_ok=True)
    with open(folder / "_windows.jsonl", "a", encoding="utf-8", newline="\n") as ledger:
        ledger.writelines(json.dumps(row) + "\n" for row in rows)


def write_sound(root, files, day=DAY):
    """files: (start_ms, name, recorded bytes)."""
    folder = root / "audio" / day
    folder.mkdir(parents=True, exist_ok=True)
    with open(folder / "_windows.jsonl", "a", encoding="utf-8", newline="\n") as ledger:
        for start, name, data in files:
            (folder / name).write_bytes(data)
            ledger.write(json.dumps({"start_ms": start, "end_ms": start + 7_200_000, "status": "saved", "file": name,
                                     "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}) + "\n")


def hostile(root):
    """Markup and scripts in every field, including a time zone, an ID and (where the system allows) file names."""
    talks = [talk(f"id-{n}{text}", text, [
        {"type": "heading2", "content": f"part {text}"},
        line(f"needle {text}", speaker=text),
        {"type": text, "content": text, "startTime": text, "children": [line(text, speaker=text)]},
    ]) for n, text in enumerate(PAYLOADS)]
    talks.append(talk("proto", "__proto__", [line("constructor")], **{"__proto__": {"polluted": True}}))
    talks.append({"id": "markdown", "title": "Markdown only", "startTime": f"{DAY}T10:00:00-05:00",
                  "endTime": f"{DAY}T10:01:00-05:00", "markdown": "\n".join(f"[needle]({p})" for p in PAYLOADS)})
    write_day(root, [talks], timezone="<img src=x onerror=window.pwned=1>")
    for name in ("<img src=x onerror=window.pwned=1>.json", "javascript:window.pwned=1", "txt\u202egnp.exe",
                 "&lt;b&gt;.json", "'-window.pwned-'.json"):
        try:
            (root / "lifelogs" / DAY / name).write_text("x")
        except OSError:
            pass                                # Windows refuses some of these


def tampered(root):
    """The demo with one byte changed in a page and in a recording, one file missing and one added."""
    shutil.copytree(DEMO, root)
    page = root / "lifelogs/2026-10-03/page-0001.json"
    data = page.read_bytes()
    page.write_bytes(data.replace(b"seed library", b"seed librarx", 1))
    sound = root / "audio/2026-10-04/1000-1200.ogg"
    data = bytearray(sound.read_bytes())
    data[-1] ^= 1
    sound.write_bytes(data)
    (root / "audio/2026-10-04/1600-1800.ogg").unlink()
    (root / "lifelogs/2026-10-04/page-0002.json").write_text('{"data":{"lifelogs":[]}}')


def private(root):
    """Private marks an export doesn't have today, in each place the viewer would honour one."""
    write_day(root, [[
        talk("flag", "SECRET title", [line("SECRET flagged")], "08:00:00", "08:05:00", isPrivate=True),
        talk("line", "SECRET by line", [line("SECRET one", "08:30:00"), line("fine", "08:31:00", private=True)],
             "08:30:00", "08:35:00"),
        talk("span", "SECRET overlap", [line("SECRET two", "12:59:00")], "12:50:00", "13:05:00"),
        talk("stray", "SECRET stray line", [line("SECRET three", "13:10:00")], "15:00:00", "15:05:00"),
        talk("before", "Ends as it starts", [line("public one", "12:58:00")], "12:55:00", "12:59:00"),
        talk("open", "Open", [line("public two", "16:00:00")], "16:00:00", "16:05:00")],
    ], withheld=[{"startTime": f"{DAY}T12:59:00-05:00", "endTime": f"{DAY}T13:30:00-05:00"}])
    noon = 1_791_046_800_000                    # 12:00 in Chicago
    write_sound(root, [(noon, "1200-1400.ogg", b"OggS secret"), (noon + 4 * 3_600_000, "1600-1800.ogg", b"OggS open")])


def unfinished(root):
    """A day with no record yet, a gap in its pages, and the odds and ends an interrupted run leaves."""
    write_day(root, [[talk("a", "Morning", [line("hello")])], [], [talk("a", "Morning, again", [line("hello again")],
              updatedAt=f"{DAY}T12:00:00Z"), {"id": "no-times"}]], complete=False)
    (root / "lifelogs" / DAY / "page-0002.json").unlink()
    (root / "lifelogs" / DAY / "page-0004.json.part").write_text("{")
    (root / "lifelogs" / DAY / ".DS_Store").write_text("x")
    write_sound(root, [(1_791_032_400_000, "0800-1000.ogg", b"OggS old copy"),
                       (1_791_032_400_000, "0800-1000.recheck-1791100000.ogg", b"OggS new copy")])
    with open(root / "audio" / DAY / "_windows.jsonl", "a", encoding="utf-8") as ledger:
        ledger.write('{"start_ms": 179103')


def damaged(root):
    """Records that disagree with themselves, or that the exporter couldn't have written."""
    write_day(root, [[talk("a", "Count is wrong", [line("counted")])]], count=5)
    write_day(root, [[talk("b", "HIDDEN", [line("HIDDEN")])]], day="2026-10-05", withheld=[{"startTime": "noon"}])
    write_day(root, [[talk("c", "HIDDEN", [line("HIDDEN")])]], day="2026-10-06")
    marker = root / "lifelogs/2026-10-06/_complete.json"
    marker.write_text(marker.read_text().replace("page-0001.json", "../2026-10-03/page-0001.json"))


def conflicts(root):
    """Recordings whose lines in the day's list disagree. Only the one listed twice identically is any good."""
    write_day(root, [[talk("a", PAYLOADS[1], [line(f"at {hour}", f"{hour:02d}:30:00") for hour in range(8, 24, 2)],
                           "08:00:00", "23:00:00")]])
    folder = root / "audio" / DAY
    folder.mkdir(parents=True)
    rows = []
    for hour in range(8, 22, 2):
        name, data = f"{hour:02d}00-{hour + 2:02d}00.ogg", f"OggS sound at {hour}".encode()
        (folder / name).write_bytes(data)
        good = {"start_ms": at(hour), "end_ms": at(hour + 2), "status": "saved", "file": name, "bytes": len(data),
                "sha256": hashlib.sha256(data).hexdigest()}
        rows += {
            8: [good, {**good, "start_ms": at(22), "end_ms": at(24)}],      # same bytes, another time
            10: [{**good, "bytes": len(data) + 1}, good],                   # a wrong size, then a right one
            12: [good, {**good, "sha256": "0" * 64}],
            14: [good, good],
            16: [{**good, "sha256": [good["sha256"]]}, good],               # one line unusable, then a right one
            18: [{**good, "start_ms": at(18, "2020-01-01"), "end_ms": at(20, "2020-01-01")}],
            20: [good, {**good, "status": "empty"}],
        }[hour]
    write_rows(root, [*rows, {**rows[0], "file": PAYLOADS[1]}])


def half_private(root):
    """Private times that can only partly be read, with recordings and text across them and the next day."""
    write_day(root, [[talk("a", "SECRET morning", [line("SECRET one")])]],
              withheld=[{"startTime": f"{DAY}T12:00:00-05:00", "endTime": f"{DAY}T13:00:00-05:00"},
                        {"startTime": "noon", "endTime": None}])
    write_sound(root, [(at(8), "0800-1000.ogg", b"OggS SECRET"), (at(12), "1200-1400.ogg", b"OggS SECRET too")])
    late = {**talk("late", "SECRET midnight", [line("SECRET two", "23:55:00")], "23:50:00"),
            "endTime": "2026-10-04T00:10:00-05:00"}
    write_day(root, [[late, {**talk("b", "Next day", []), "startTime": "2026-10-04T09:00:00-05:00",
                             "endTime": "2026-10-04T09:05:00-05:00"}]], day="2026-10-04")
    write_sound(root, [(at(22), "2200-0000.ogg", b"OggS SECRET three"), (at(32), "0800-1000.ogg", b"OggS open")], day="2026-10-04")
    # A damaged record still protects the part of the next day that its readable Private time covers.
    write_day(root, [[]], day="2026-10-06", count="none",
              withheld=[{"startTime": "2026-10-06T23:00:00-05:00", "endTime": "2026-10-07T01:00:00-05:00"}])
    write_day(root, [[{**talk("c", "SECRET past midnight", [line("SECRET four")]),
                       "startTime": "2026-10-07T00:30:00-05:00", "endTime": "2026-10-07T00:40:00-05:00"}]], day="2026-10-07")
    write_sound(root, [(at(24, "2026-10-06"), "0000-0200.ogg", b"OggS SECRET four")], day="2026-10-07")


def skipped_midnight(root):
    """Santiago, where September 6 starts at 1 am. Its Private times are damaged; the evening before is fine."""
    def on(id_, title, start, end):
        return {**talk(id_, title, []), "startTime": start, "endTime": end}
    write_day(root, [[on("a", "Late evening", "2026-09-05T23:10:00-04:00", "2026-09-05T23:50:00-04:00")]],
              day="2026-09-05", timezone="America/Santiago")
    write_day(root, [[]], day="2026-09-06", timezone="America/Santiago", withheld=["damaged"])
    write_day(root, [[on("b", "SECRET", "2026-09-06T01:00:00-03:00", "2026-09-06T01:05:00-03:00")]],
              day="2026-09-07", timezone="America/Santiago")
    start = 1_788_660_000_000                   # 22:00 in Santiago on September 5; the day ends two hours later
    write_sound(root, [(start, "2200-0100.ogg", b"OggS evening")], day="2026-09-05")
    write_sound(root, [(start + 7_200_000, "0100-0300.ogg", b"OggS SECRET")], day="2026-09-06")


def odd_types(root):
    """Values of the wrong type everywhere, and records that are missing or aren't what they should be."""
    trap = {"toString": 1, "valueOf": None}
    nodes = [{"type": trap, "content": f"after a trap {PAYLOADS[1]}"}, {"type": ["heading1"], "content": trap}, {"type": 7, "content": 7},
             {"type": "heading2", "content": None}, None, "text", [], {"content": "children", "children": "none"},
             line("odd speaker", speaker=["a"]), line("odd time") | {"startTime": trap, "endTime": 5}]
    write_day(root, [[talk("a", trap, nodes, updatedAt=trap), talk("b", "Markdown", trap, markdown=trap),
                      talk(trap, "No ID", []), talk("c", "Bad start", []) | {"startTime": trap}]], timezone=trap)
    write_sound(root, [(at(8), "0800-1000.ogg", b"OggS")])
    (root / "audio" / DAY / "_windows.jsonl").unlink()
    for number, body in enumerate(({"data": {"lifelogs": {"length": 1}}}, {"data": None}, [], "page"), 10):
        day = f"2026-10-{number}"
        write_day(root, [[]], day=day)
        data = json.dumps(body).encode()
        (root / "lifelogs" / day / "page-0001.json").write_bytes(data)
        marker = root / "lifelogs" / day / "_complete.json"
        marker.write_text(json.dumps({**json.loads(marker.read_text()),
                                      "pages": [{"file": "page-0001.json", "sha256": hashlib.sha256(data).hexdigest()}]}))
    # Marked Private, at a time that can't be read.
    write_day(root, [[talk("d", "SECRET", [line("SECRET")], isPrivate=True) | {"startTime": "noon"},
                      talk("e", "SECRET too", [line("SECRET")])]], day="2026-10-20")
    write_sound(root, [(at(8, "2026-10-20"), "0800-1000.ogg", b"OggS SECRET")], day="2026-10-20")


def heavy(root):
    """Enough to freeze a page that isn't careful."""
    write_day(root, [[talk("long", "needle " * 500, [line("needle " * 40_000), line("start " + "x" * 50_000 + " needle end")]),
                      talk("many", "Many lines", [line(f"line {n}") for n in range(3000)], "10:00:00", "11:00:00")]])
    for number in range(40):
        day = (dt.date(2026, 11, 2) + dt.timedelta(days=number)).isoformat()
        write_sound(root, [(at(hour, day), f"{hour:02d}00-{hour + 2:02d}00.ogg", f"OggS {day} {hour}".encode())
                           for hour in range(0, 24, 2)], day=day)


ALL = {make.__name__: make for make in (hostile, tampered, private, unfinished, damaged, conflicts, half_private, skipped_midnight,
                                        odd_types, heavy)}

if __name__ == "__main__":
    for name, make in ALL.items():
        make(Path(sys.argv[1]) / name)
