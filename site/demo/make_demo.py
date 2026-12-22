"""Writes the made-up export that the website's demo opens.

    python site/demo/make_demo.py

Everything in it is invented: the people, what they say, the dates and the sound. The folder has the same
layout and fingerprints as one written by api_export.py, so the demo goes through the same checks as a real
export. The one addition is `withheld` in _complete.json: the times of a Private stretch, with none of its
words. api_export.py never writes that (see README.md).

The sound is Ogg Opus with no voices in it: a short soft tone where each line begins, at a pitch that stands
for the speaker, and silence between. The standard library has no Opus encoder, so each tone is one packet,
made once by encoding a plain sine wave, and repeated here.

Standard library only. The same script always writes the same bytes, and a test compares them.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import shutil
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ZONE_NAME = "America/Chicago"
ZONE = dt.timezone(dt.timedelta(hours=-5))      # Chicago in early October; no time zone database needed
WINDOW = dt.timedelta(hours=2)                  # api_export.py asks for audio two hours at a time
EXPORTED = "2026-10-06T08:00:00-05:00"

# (start, title, [(heading, [(speaker, line), ...]), ...])
DAYS = {
    "2026-10-03": {
        "withheld": [],
        "talks": [
            ("08:06", "Sorting the seed library", [
                ("Finding a system", [
                    ("Odette", "I found three envelopes marked beans, question mark."),
                    ("You", "Let's grow one of each and label them properly this time."),
                    ("Odette", "The library table is ours until noon, so we could sort by planting month."),
                    ("You", "Month first, then colour. People remember the colour of a flower."),
                ]),
                ("Before the swap", [
                    ("Odette", "The seed swap is on the seventeenth. We need forty more envelopes."),
                    ("You", "I'll fold them from the old maps. They look nicer than plain paper."),
                    ("Odette", "Keep one map back. The one with the river is too good to cut up."),
                ]),
            ]),
            ("12:08", "The gate that sings", [
                (None, [
                    ("Bram", "Your gate is playing the same two notes every time the wind gets up."),
                    ("You", "I know. The cat has started answering it."),
                    ("Bram", "It's only the top hinge. A drop of oil and a quarter turn on the screw."),
                    ("You", "Can I borrow your long screwdriver? Mine is holding up a tomato plant."),
                    ("Bram", "Keep it until Tuesday. Then I need it for the bird box."),
                ]),
            ]),
            ("14:41", "A walk on Sunday", [
                ("The plan", [
                    ("You", "Let's meet at the trailhead at nine. I'll bring the coffee."),
                    ("Wren", "Nine is fine. The ridge path is open again, and it's drier than the creek."),
                    ("You", "Ridge up, creek down? We can turn round if it's muddy."),
                    ("Wren", "Good. I'll bring the small telescope. The hawks are moving this week."),
                ]),
                ("Who brings what", [
                    ("You", "Coffee, pears, and the first aid kit for me."),
                    ("Wren", "Telescope, sandwiches, and a dry pair of socks for whoever falls in."),
                ]),
            ]),
            ("18:07", "Dumplings, second attempt", [
                (None, [
                    ("Odette", "Less water this time. Last week's dough could have been wallpaper paste."),
                    ("You", "Two hundred grams of flour, one hundred of water, and we wait half an hour."),
                    ("Odette", "What's in the filling?"),
                    ("You", "Mushroom, cabbage and too much ginger. I like too much ginger."),
                    ("Odette", "Write it down, then. You never remember what worked."),
                ]),
            ]),
        ],
    },
    "2026-10-04": {
        "withheld": [("12:30", "13:20")],
        "talks": [
            ("10:04", "Hawks from the ridge", [
                ("Counting", [
                    ("Wren", "Eleven so far, and two I couldn't be sure of."),
                    ("You", "Put the two down as maybes. Someone always argues with a round number."),
                    ("Wren", "There, over the water tower. It's turning, look at the tail."),
                    ("You", "Got it. That makes twelve, and a very cold cup of coffee."),
                ]),
                ("The way down", [
                    ("Wren", "The creek path is a creek. Shall we go back along the ridge?"),
                    ("You", "Ridge. I like these socks."),
                ]),
            ]),
            ("16:03", "Returning the screwdriver", [
                (None, [
                    ("You", "One long screwdriver, clean, and the gate has stopped singing."),
                    ("Bram", "I'll miss it. So will the cat."),
                    ("You", "Do you want a hand with the bird box on Tuesday?"),
                    ("Bram", "Yes, please. Bring pencils. I've measured it twice and got two answers."),
                ]),
            ]),
            ("20:05", "Planning the week", [
                (None, [
                    ("You", "Bird box on Tuesday, envelopes by Thursday, and nothing at all on Friday."),
                    ("Odette", "Nothing at all is a good plan. Shall I hold you to it?"),
                    ("You", "Please do. And remind me the dumplings need less ginger."),
                    ("Odette", "You said you liked too much ginger."),
                    ("You", "I said that before I ate them."),
                ]),
            ]),
        ],
    },
}

# --------------------------------------------------------------------------
# Lifelogs, shaped like the API's responses


def moment(day: str, clock: str) -> dt.datetime:
    return dt.datetime.fromisoformat(f"{day}T{clock}:00").replace(tzinfo=ZONE)


def milliseconds(when: dt.datetime) -> int:
    return round(when.timestamp() * 1000)


def lifelog(day: str, number: int, clock: str, title: str, parts: list) -> tuple[dict, list]:
    """One conversation, and (time, speaker) for each of its lines."""
    start = now = moment(day, clock)
    contents = [{"type": "heading1", "content": title}]
    markdown = [f"# {title}"]
    spoken = []
    for heading, lines in parts:
        if heading:
            contents.append({"type": "heading2", "content": heading})
            markdown.append(f"## {heading}")
        for speaker, text in lines:
            end = now + dt.timedelta(seconds=round(len(text.split()) / 2.6 + 0.6, 1))
            contents.append({
                "type": "blockquote", "content": text, "speakerName": speaker,
                "startTime": now.isoformat(timespec="milliseconds"),
                "endTime": end.isoformat(timespec="milliseconds"),
                "startOffsetMs": milliseconds(now) - milliseconds(start),
                "endOffsetMs": milliseconds(end) - milliseconds(start)})
            markdown.append(f"- {speaker}: {text}")
            spoken.append((now, speaker))
            now = end + dt.timedelta(seconds=0.8)
    end = now + dt.timedelta(seconds=1)
    return {"id": f"demo-{day}-{number}", "title": title, "markdown": "\n\n".join(markdown),
            "startTime": start.isoformat(timespec="milliseconds"),
            "endTime": end.isoformat(timespec="milliseconds"), "contents": contents}, spoken


# --------------------------------------------------------------------------
# Sound

# One 20 ms Opus packet each, from the middle of a 400, 500 and 600 Hz sine wave encoded at 16 kbit/s.
LOW, MIDDLE, HIGH = (bytes.fromhex(packet) for packet in (
    "f8bd8460b250ae886b8235952e1cdc88d7c768a93fecdf9c3f28f6817baf77ecdb03fc3738704ff9",
    "f8bd7742cec390482dcac781430bf793a316725fa2cd043eaa7626564d58a91b356633a6082b65e1",
    "f8bd483cc2c3bf0adcc91fdef6ae24bdfc310b0a7030b460be07733dbf8f57112b48ffa1836f51d1"))
VOICES = {"You": LOW, "Odette": HIGH, "Bram": MIDDLE, "Wren": HIGH}
SILENCE = bytes.fromhex("f8fffe")               # 20 ms of silence
NOTHING = bytes.fromhex("fb06")                 # 120 ms in which nothing is sent, as a speech codec does in a pause
TICK = 960                                      # samples in 20 ms
PRE_SKIP = 312


def crc_table() -> list[int]:
    table = []
    for value in range(256):
        value <<= 24
        for _ in range(8):
            value = (value << 1) ^ 0x04C11DB7 if value & 0x80000000 else value << 1
        table.append(value & 0xFFFFFFFF)
    return table


CRC = crc_table()


def ogg_page(packets: list[bytes], flags: int, granule: int, sequence: int) -> bytes:
    lacing = b"".join(b"\xff" * (len(p) // 255) + bytes([len(p) % 255]) for p in packets)
    header = struct.pack("<4sBBqIIIB", b"OggS", 0, flags, granule, 0x4B454550, sequence, 0, len(lacing))
    page = bytearray(header + lacing + b"".join(packets))
    crc = 0
    for byte in page:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ CRC[(crc >> 24) ^ byte]
    page[22:26] = struct.pack("<I", crc)
    return bytes(page)


def sound(window_start: dt.datetime, spoken: list) -> bytes:
    """Ogg Opus from the start of the window until just after its last line."""
    ticks: list[tuple[bytes, int]] = []         # (packet, how many 20 ms ticks it lasts)
    length = 0

    def quiet_until(tick: int) -> None:
        nonlocal length
        first = length
        while length < tick:
            # Real silence first, so there is nothing left to fade out, then nothing at all.
            packet, lasts = (NOTHING, 6) if length - first >= 25 and tick - length >= 6 else (SILENCE, 1)
            ticks.append((packet, lasts))
            length += lasts

    for when, speaker in spoken:
        quiet_until(round((when - window_start).total_seconds() * 50))
        ticks.extend([(VOICES[speaker], 1)] * 30)
        length += 30
    quiet_until(length + 100)

    tags = b"OpusTags" + struct.pack("<I", 4) + b"demo" + struct.pack("<I", 0)
    head = b"OpusHead" + struct.pack("<BBHIhB", 1, 1, PRE_SKIP, 48000, 0, 0)
    pages = [ogg_page([head], 2, 0, 0), ogg_page([tags], 0, 0, 1)]
    batch, granule, begun = [], 0, 0
    for index, (packet, lasts) in enumerate(ticks):
        batch.append(packet)
        granule += lasts * TICK
        last = index == len(ticks) - 1
        if last or granule - begun >= 48000 * 4:
            pages.append(ogg_page(batch, 4 if last else 0, granule, len(pages)))
            batch, begun = [], granule
    return b"".join(pages)


# --------------------------------------------------------------------------
# The folder

def as_json(value, indent: int | None = None) -> bytes:
    return (json.dumps(value, ensure_ascii=False, indent=indent) + "\n").encode()


def build() -> dict[str, bytes]:
    """Every file of the export, by its path inside the folder."""
    files: dict[str, bytes] = {}
    for day, plan in DAYS.items():
        talks = [lifelog(day, n, *talk) for n, talk in enumerate(plan["talks"], 1)]
        page = as_json({"data": {"lifelogs": [log for log, _ in talks]},
                        "meta": {"lifelogs": {"nextCursor": None, "count": len(talks)}}}, indent=1)
        marker = {"day": day, "lifelogs": len(talks),
                  "pages": [{"file": "page-0001.json", "sha256": hashlib.sha256(page).hexdigest()}],
                  "timezone": ZONE_NAME}
        if plan["withheld"]:
            marker["withheld"] = [{"startTime": moment(day, a).isoformat(), "endTime": moment(day, b).isoformat()}
                                  for a, b in plan["withheld"]]
        files[f"lifelogs/{day}/page-0001.json"] = page
        files[f"lifelogs/{day}/_complete.json"] = as_json(marker)

        spoken = [line for _, lines in talks for line in lines]
        ledger = b""
        for hour in range(0, 24, 2):
            start = moment(day, f"{hour:02d}:00")
            record = {"start_ms": milliseconds(start), "end_ms": milliseconds(start + WINDOW), "checked": EXPORTED}
            inside = [line for line in spoken if start <= line[0] < start + WINDOW]
            if inside:
                name = f"{hour:02d}00-{hour + 2:02d}00.ogg"
                data = sound(start, inside)
                files[f"audio/{day}/{name}"] = data
                record.update(status="saved", file=name, bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
            else:
                record.update(status="empty", http=404)
            ledger += as_json(record)
        files[f"audio/{day}/_windows.jsonl"] = ledger
    return dict(sorted(files.items()))


def write(folder: Path) -> None:
    """Writes the export to folder/archive, and the list of its files a browser needs to fetch them."""
    files = build()
    shutil.rmtree(folder / "archive", ignore_errors=True)
    for path, data in files.items():
        target = folder / "archive" / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    (folder / "files.json").write_bytes(as_json(list(files), indent=1))


if __name__ == "__main__":
    write(Path(sys.argv[1]) if len(sys.argv) > 1 else HERE)
