"""Synthetic export folders for the Lifelog viewer tests, laid out as api_export.py writes them.

    python tests/lifelog_fixtures.py OUT    writes them all, to open in a browser by hand
"""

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


ALL = {"hostile": hostile, "tampered": tampered, "private": private, "unfinished": unfinished, "damaged": damaged}

if __name__ == "__main__":
    for name, make in ALL.items():
        make(Path(sys.argv[1]) / name)
