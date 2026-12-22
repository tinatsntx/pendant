// Reads a folder written by api_export.py and checks it against the fingerprints the exporter saved in it.
// Nothing in this file touches the page, the network or storage. The layout, from api_export.py:
//
//   lifelogs/YYYY-MM-DD/page-NNNN.json   raw API responses
//   lifelogs/YYYY-MM-DD/_complete.json   the day's pages, each with its SHA-256; absent until the day is over
//   audio/YYYY-MM-DD/HHMM-HHMM.ogg       Ogg Opus, up to two hours each
//   audio/YYYY-MM-DD/_windows.jsonl      one line per window asked for, with the size and SHA-256 of what was saved
//   _runs/*.json                         a summary of each run
//
// Every name, time and word in the folder is untrusted. A page or recording is used only when its bytes match
// their fingerprint. The one exception is a page of an unfinished day, which has no fingerprint to match: it is
// used, and labelled as not checked.
"use strict";

const KeeperExport = (() => {
  const MB = 1024 * 1024;
  const LIMITS = { record: MB, ledger: 8 * MB, page: 16 * MB, audio: 512 * MB };
  const MAX_WINDOW = 2 * 60 * 60 * 1000;
  const MAX_TALK = 48 * 60 * 60 * 1000;
  const HEX = /^[0-9a-f]{64}$/;
  const PAGE = /^page-(\d{4,6})\.json$/;
  const AUDIO = /^\d{4}-\d{4}(\.recheck-\d{1,20})?\.ogg$/;
  const TIME = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:?\d{2})$/i;

  class ExportError extends Error {}

  // ---- Small readers

  const pageName = (number) => `page-${String(number).padStart(4, "0")}.json`;
  const isObject = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
  const text = (value) => (typeof value === "string" ? value.trim() : "");

  function isDay(name) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(name)) return false;
    const date = new Date(`${name}T00:00:00Z`);
    return !Number.isNaN(date.getTime()) && date.toISOString().startsWith(name);
  }

  // A time without an offset is refused, because its instant is unknown.
  function instant(value) {
    if (typeof value !== "string" || !TIME.test(value)) return null;
    const time = Date.parse(value.replace(/([+-]\d{2})(\d{2})$/, "$1:$2"));
    return Number.isNaN(time) ? null : time;
  }

  function validZone(name) {
    if (typeof name !== "string" || !name || name.length > 64) return null;
    try {
      return new Intl.DateTimeFormat("en", { timeZone: name }).resolvedOptions().timeZone && name;
    } catch {
      return null;
    }
  }

  const decode = (buffer) => new TextDecoder("utf-8", { fatal: true }).decode(buffer);

  async function sha256(buffer) {
    const digest = await crypto.subtle.digest("SHA-256", buffer);
    return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join("");
  }

  const isSystemFile = (path) => {
    const name = path.slice(path.lastIndexOf("/") + 1);
    return name === ".DS_Store" || name.startsWith("._");
  };

  // ---- Lifelogs

  // An export has no way to mark something Private. These flags are honoured in case one ever does.
  const saysPrivate = (item) => ["private", "isPrivate", "withheld"].some((key) => item[key] !== undefined
    && item[key] !== null && item[key] !== false);

  // The lines of a conversation, or null if any of it says it is Private.
  function readLines(raw, title) {
    const lines = [];
    const stack = Array.isArray(raw.contents) ? raw.contents.slice().reverse() : [];
    while (stack.length) {
      const node = stack.pop();
      if (!isObject(node)) continue;
      if (saysPrivate(node)) return null;
      const words = text(node.content);
      const heading = /^heading[1-3]$/.test(node.type);
      if (words && !(heading && !lines.length && words === title)) {
        lines.push({ heading, text: words, speaker: text(node.speakerName).slice(0, 256),
          start: instant(node.startTime), end: instant(node.endTime) });
      }
      if (Array.isArray(node.children)) for (let i = node.children.length - 1; i >= 0; i--) stack.push(node.children[i]);
    }
    if (!lines.length) {
      for (const line of text(raw.markdown).split(/\r?\n/)) {
        if (line.trim()) lines.push({ heading: false, text: line.trim(), speaker: "", start: null, end: null });
      }
    }
    return lines;
  }

  const overlaps = (start, end, stretches) => stretches.some((s) => start < s.end && end > s.start);

  // Whether a conversation, or any line in it, touches one of the stretches.
  const touches = (talk, stretches) => overlaps(talk.start, Math.max(talk.end, talk.start + 1), stretches)
    || talk.lines.some((line) => line.start !== null
      && overlaps(line.start, Math.max(line.end ?? 0, line.start + 1), stretches));

  // ---- The folder

  // files: [{ path, file }], where path is relative to the folder the person chose.
  // Returns the export with every lifelog page checked. Recordings are "waiting" until checkSound or openSound.
  async function read(files, { digest = sha256, onProgress = () => {} } = {}) {
    const byPath = new Map();
    const report = new Map();   // path -> { path, state, why }
    const mark = (path, state, why = "") => report.set(path, { path, state, why });
    for (const { path, file } of files) if (!isSystemFile(path)) byPath.set(path, file);

    const inside = { lifelogs: new Map(), audio: new Map() };
    for (const path of byPath.keys()) {
      const [top, day, name, ...rest] = path.split("/");
      if (top === "_runs" && day && day.endsWith(".json") && name === undefined) {
        mark(path, "record");
      } else if (Object.hasOwn(inside, top) && name !== undefined && !rest.length && isDay(day)) {
        if (!inside[top].has(day)) inside[top].set(day, new Set());
        inside[top].get(day).add(name);
      } else {
        mark(path, "extra", "Not part of an export.");
      }
    }
    if (!inside.lifelogs.size && !inside.audio.size) {
      throw new ExportError("That folder isn't an export. Choose the folder that contains “lifelogs” and “audio”.");
    }

    // Reads a file whole, or says why it can't.
    async function load(path, limit) {
      const file = byPath.get(path);
      if (file.size > limit) return { why: "Too big to read safely." };
      try {
        return { buffer: await file.arrayBuffer() };
      } catch {
        return { why: "It couldn't be read. It may have been moved or changed since you opened the folder." };
      }
    }

    const days = new Map();
    const dayOf = (day) => {
      if (!days.has(day)) days.set(day, { day, zone: null, notes: [], talks: [], withheld: [] });
      return days.get(day);
    };
    const withheld = [];
    const pages = [];           // the pages to read: { day, path, sha256 or null }
    const expected = new Map(); // day -> how many lifelogs its record promises
    const incomplete = new Set(); // days with a listed page missing

    // 1. The day records, first, because one day's Private stretch can reach into the next day's page.
    for (const [day, names] of [...inside.lifelogs].sort()) {
      const folder = `lifelogs/${day}/`;
      const entry = dayOf(day);
      const present = [...names].filter((name) => PAGE.test(name) && pageName(Number(PAGE.exec(name)[1])) === name).sort();
      for (const name of names) {
        if (name !== "_complete.json" && !present.includes(name)) {
          mark(folder + name, "extra", name.endsWith(".part") ? "An unfinished write." : "Not part of an export.");
        }
      }
      if (!names.has("_complete.json")) {
        if (!present.length) continue;
        const last = Number(PAGE.exec(present.at(-1))[1]);
        for (let number = 1; number <= Math.min(last, 2000); number++) {
          if (!names.has(pageName(number))) mark(folder + pageName(number), "missing", "A later page is here, but this one isn't.");
        }
        for (const name of present) pages.push({ day, path: folder + name, sha256: null });
        entry.notes.push("The export hadn't finished this day, so its text has no fingerprint to check against.");
        continue;
      }
      const record = await readDayRecord(day, folder);
      if (!record) {
        entry.notes.push("This day's record is damaged, so its text can't be checked and isn't shown.");
        for (const name of present) mark(folder + name, "unread", "The day's record is damaged, so this can't be checked.");
        continue;
      }
      entry.zone = record.zone;
      entry.withheld = record.withheld;
      withheld.push(...record.withheld);
      expected.set(day, record.count);
      const listed = new Set(record.pages.map((page) => page.file));
      for (const name of present) if (!listed.has(name)) mark(folder + name, "extra", "The day's record doesn't list it.");
      for (const page of record.pages) {
        if (names.has(page.file)) pages.push({ day, path: folder + page.file, sha256: page.sha256 });
        else {
          mark(folder + page.file, "missing", "The day's record lists it.");
          incomplete.add(day);
        }
      }
    }

    async function readDayRecord(day, folder) {
      const path = `${folder}_complete.json`;
      const { buffer, why } = await load(path, LIMITS.record);
      if (!buffer) return void mark(path, "unread", why);
      try {
        const raw = JSON.parse(decode(buffer));
        if (raw.day !== day || !Number.isSafeInteger(raw.lifelogs) || !Array.isArray(raw.pages) || !raw.pages.length
          || !raw.pages.every((page, i) => page.file === pageName(i + 1) && HEX.test(page.sha256))) throw new Error();
        // Only the website's demo has this. A stretch that can't be read withholds the whole day.
        let stretches = [];
        if (raw.withheld !== undefined) {
          stretches = raw.withheld.map((s) => ({ start: instant(s.startTime), end: instant(s.endTime) }));
          if (!stretches.every((s) => s.start !== null && s.end !== null && s.end > s.start)) throw new Error();
        }
        mark(path, "record");
        return { count: raw.lifelogs, pages: raw.pages, zone: validZone(raw.timezone), withheld: stretches };
      } catch {
        return void mark(path, "altered", "The day's record isn't one the exporter could have written.");
      }
    }

    // 2. The pages.
    const talks = new Map();    // lifelog ID -> conversation, so one saved on two days shows once
    const hidden = new Set();   // the IDs of conversations that say they are Private
    const found = new Map();    // day -> how many lifelogs its good pages hold, or null if any page is no good
    let done = 0;
    for (const page of pages) {
      const entry = dayOf(page.day);
      const spoil = (state, why) => {
        mark(page.path, state, why);
        found.set(page.day, null);
      };
      onProgress(done++, pages.length);
      const { buffer, why } = await load(page.path, LIMITS.page);
      if (!buffer) { spoil("unread", why); continue; }
      if (page.sha256 && (await digest(buffer)) !== page.sha256) {
        spoil("altered", "It doesn't match its fingerprint, so its text isn't shown.");
        continue;
      }
      let raws;
      let more;
      try {
        const body = JSON.parse(decode(buffer));
        raws = body.data.lifelogs;
        more = body.meta?.lifelogs?.nextCursor;
        if (!Array.isArray(raws)) throw new Error();
      } catch {
        spoil("unread", "It isn't a page of lifelogs.");
        continue;
      }
      if (page.sha256) mark(page.path, "ok");
      else mark(page.path, "unlisted", "Shown, but the export has no fingerprint for it yet.");
      if (found.get(page.day) !== null) found.set(page.day, (found.get(page.day) ?? 0) + raws.length);
      if (!page.sha256 && more && page === pages.findLast((p) => p.day === page.day)) {
        entry.notes.push("The exporter stopped partway through this day.");
      }

      let unusable = 0;
      for (const raw of raws) {
        const id = isObject(raw) ? raw.id : null;
        const start = isObject(raw) ? instant(raw.startTime) : null;
        const end = isObject(raw) ? instant(raw.endTime) : null;
        if (typeof id !== "string" || !id || start === null || end === null || end < start || end - start > MAX_TALK) {
          unusable++;
          continue;
        }
        const title = text(raw.title).slice(0, 4096);
        const lines = saysPrivate(raw) ? null : readLines(raw, title);
        if (!lines) {
          const stretch = { start, end: Math.max(end, start + 1) };
          hidden.add(id);
          withheld.push(stretch);
          entry.withheld.push(stretch);
          continue;
        }
        const talk = { id, day: page.day, title, start, end, lines, checked: page.sha256 !== null,
          updated: instant(raw.updatedAt) ?? 0 };
        const other = talks.get(id);
        if (!other || (talk.checked - other.checked || talk.updated - other.updated) > 0) talks.set(id, talk);
      }
      if (unusable) entry.notes.push(`${unusable} ${unusable === 1 ? "entry has" : "entries have"} no usable time and ${unusable === 1 ? "isn't" : "aren't"} shown.`);
    }
    for (const [day, count] of expected) {
      if (typeof found.get(day) === "number" && found.get(day) !== count && !incomplete.has(day)) {
        mark(`lifelogs/${day}/_complete.json`, "altered", `It promises ${count} entries, and the day's pages hold ${found.get(day)}.`);
      }
    }
    // A conversation that touches a Private stretch is withheld whole: no title, no words, nothing to search.
    // This waits until every page is read, because a later page can mark time that an earlier one covers.
    for (const talk of talks.values()) {
      if (!hidden.has(talk.id) && !touches(talk, withheld)) dayOf(talk.day).talks.push(talk);
    }

    // 3. The recordings. Sizes and names now, fingerprints later: there can be many gigabytes.
    const sounds = new Map();   // "start-end" -> { start, end, files: [newest first] }
    for (const [day, names] of [...inside.audio].sort()) {
      const folder = `audio/${day}/`;
      const entry = dayOf(day);
      const listed = new Set();
      if (names.has("_windows.jsonl")) {
        const path = `${folder}_windows.jsonl`;
        const { buffer, why } = await load(path, LIMITS.ledger);
        let ledger = "";
        try {
          if (buffer) ledger = decode(buffer);
          mark(path, buffer ? "record" : "unread", why);
        } catch {
          mark(path, "altered", "It isn't text the exporter could have written.");
        }
        let bad = 0;
        for (const line of ledger.split("\n")) {
          if (!line.trim()) continue;
          let saved;
          try {
            saved = JSON.parse(line);
            if (!Number.isSafeInteger(saved.start_ms) || !Number.isSafeInteger(saved.end_ms) || saved.end_ms <= saved.start_ms
              || saved.end_ms - saved.start_ms > MAX_WINDOW) throw new Error();
            if (saved.status === "empty") continue;
            if (saved.status !== "saved" || !AUDIO.test(saved.file) || !HEX.test(saved.sha256)
              || !Number.isSafeInteger(saved.bytes)) throw new Error();
          } catch {
            bad++;
            continue;
          }
          const file = folder + saved.file;
          listed.add(saved.file);
          if (!names.has(saved.file)) mark(file, "missing", "The day's list of recordings includes it.");
          else if (byPath.get(file).size !== saved.bytes) mark(file, "altered", "Its size is wrong, so it can't be played.");
          else if (saved.bytes > LIMITS.audio) mark(file, "unread", "Too big to read safely.");
          else mark(file, "waiting");
          const key = `${saved.start_ms}-${saved.end_ms}`;
          if (!sounds.has(key)) sounds.set(key, { start: saved.start_ms, end: saved.end_ms, files: [] });
          sounds.get(key).files.unshift({ path: file, file: byPath.get(file), sha256: saved.sha256 });
        }
        if (bad) entry.notes.push(`${bad} ${bad === 1 ? "line" : "lines"} of this day's list of recordings can't be read. An export that was interrupted can leave one.`);
      }
      for (const name of names) {
        if (name === "_windows.jsonl" || listed.has(name)) continue;
        mark(folder + name, "extra", AUDIO.test(name) ? "No record of saving it, so it can't be checked or played."
          : name.endsWith(".part") ? "An unfinished write." : "Not part of an export.");
      }
    }

    const zones = [...days.values()].map((d) => d.zone).filter(Boolean);
    const fallback = zones.at(-1) ?? Intl.DateTimeFormat().resolvedOptions().timeZone;
    for (const entry of days.values()) {
      entry.zoneKnown = entry.zone !== null || zones.length > 0;
      entry.zone ??= fallback;
      entry.talks.sort((a, b) => a.start - b.start);
      entry.withheld.sort((a, b) => a.start - b.start);
    }
    return {
      days: [...days.values()].sort((a, b) => (a.day < b.day ? -1 : 1)),
      report,
      // A recording that touches a Private stretch can't be played at all, not even the rest of it.
      sounds: [...sounds.values()].sort((a, b) => a.start - b.start)
        .map((sound) => ({ ...sound, withheld: overlaps(sound.start, sound.end, withheld) })),
      digest,
    };
  }

  // The bytes of one recording, if they match their fingerprint. What gets played is these bytes, so a file
  // changed after the folder was opened is caught here.
  async function checkFile(box, item) {
    const entry = box.report.get(item.path);
    if (!item.file || !["waiting", "ok"].includes(entry.state)) return null;
    let buffer;
    try {
      buffer = await item.file.arrayBuffer();
    } catch {
      Object.assign(entry, { state: "unread", why: "It couldn't be read. It may have been moved or changed since you opened the folder." });
      return null;
    }
    if ((await box.digest(buffer)) !== item.sha256) {
      Object.assign(entry, { state: "altered", why: "It doesn't match its fingerprint, so it can't be played." });
      return null;
    }
    entry.state = "ok";
    return buffer;
  }

  // The newest good copy of a recording, or null.
  async function openSound(box, sound) {
    if (sound.withheld) return null;
    for (const item of sound.files) {
      const buffer = await checkFile(box, item);
      if (buffer) return buffer;
    }
    return null;
  }

  // Checks every recording still waiting, one at a time so only one is in memory.
  async function checkSound(box, { onProgress = () => {}, stopped = () => false } = {}) {
    const items = box.sounds.flatMap((sound) => sound.files);
    for (const [index, item] of items.entries()) {
      if (stopped()) return;
      onProgress(index, items.length);
      if (box.report.get(item.path).state === "waiting") await checkFile(box, item);
    }
  }

  const playable = (box, sound) => !sound.withheld
    && sound.files.some((item) => ["waiting", "ok"].includes(box.report.get(item.path).state));

  const soundAt = (box, time) => box.sounds.find((s) => time >= s.start && time < s.end && playable(box, s)) ?? null;

  // ---- Search

  // Matches lines that contain every word, in any order. Returns { talk, index, line } with index -1 for a title.
  function search(box, query, limit = 200) {
    const words = [...new Set(query.trim().split(/\s+/).filter(Boolean))].sort((a, b) => b.length - a.length);
    if (!words.length) return { hits: [], total: 0, pattern: null };
    const escaped = words.map((word) => word.replace(/[\\^$.*+?()[\]{}|/]/g, "\\$&"));
    const tests = escaped.map((word) => new RegExp(word, "iu"));
    const hits = [];
    let total = 0;
    for (const { talks } of box.days) {
      for (const talk of talks) {
        const check = (words_, index) => {
          if (tests.every((test) => test.test(words_)) && ++total <= limit) hits.push({ talk, index });
        };
        if (talk.title) check(talk.title, -1);
        talk.lines.forEach((line, index) => check(line.speaker ? `${line.speaker}: ${line.text}` : line.text, index));
      }
    }
    return { hits, total, pattern: new RegExp(escaped.join("|"), "giu") };
  }

  // ---- Days and times

  // Midnight at the start of a day in a time zone.
  function midnight(day, zone) {
    const format = new Intl.DateTimeFormat("en-US", { timeZone: zone, hourCycle: "h23", year: "numeric", month: "numeric",
      day: "numeric", hour: "numeric", minute: "numeric", second: "numeric" });
    const offset = (time) => {
      const part = Object.fromEntries(format.formatToParts(time).map((p) => [p.type, Number(p.value)]));
      return Date.UTC(part.year, part.month - 1, part.day, part.hour, part.minute, part.second) - time;
    };
    const wall = Date.parse(`${day}T00:00:00Z`);
    const guess = wall - offset(wall);
    return wall - offset(guess);
  }

  const nextDay = (day, by = 1) => new Date(Date.parse(`${day}T00:00:00Z`) + by * 86400000).toISOString().slice(0, 10);

  // Seconds of speech in each five minutes of a day.
  function speech(entry) {
    const start = midnight(entry.day, entry.zone);
    const end = midnight(nextDay(entry.day), entry.zone);
    const size = 5 * 60 * 1000;
    const bins = new Array(Math.ceil((end - start) / size)).fill(0);
    for (const talk of entry.talks) {
      const timed = talk.lines.filter((line) => line.start !== null);
      timed.forEach((line, i) => {
        // A line with no end lasts until the next one, up to fifteen seconds.
        const stop = line.end ?? Math.min(timed[i + 1]?.start ?? Infinity, line.start + 15000);
        for (let at = Math.max(line.start, start); at < Math.min(stop, end);) {
          const bin = Math.floor((at - start) / size);
          const until = Math.min(stop, start + (bin + 1) * size);
          bins[bin] += (until - at) / 1000;
          at = until;
        }
      });
    }
    return { start, end, size, bins: bins.map((seconds) => Math.min(seconds, size / 1000)) };
  }

  return { ExportError, read, openSound, checkSound, playable, soundAt, search, midnight, nextDay, speech };
})();

if (typeof module !== "undefined") module.exports = KeeperExport;
