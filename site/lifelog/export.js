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
// their fingerprint. The one exception is a page of a day with no completion record, which has no fingerprint to
// match: it is used, and labelled as not checked.
"use strict";

const KeeperExport = (() => {
  const MB = 1024 * 1024;
  const LIMITS = { record: MB, ledger: 8 * MB, page: 16 * MB, audio: 512 * MB };
  const HOUR = 60 * 60 * 1000;
  const MAX_WINDOW = 2 * HOUR;
  const MAX_TALK = 48 * HOUR;
  const HEX = /^[0-9a-f]{64}$/;
  const PAGE = /^page-(\d{4,6})\.json$/;
  const AUDIO = /^\d{4}-\d{4}(\.recheck-\d{1,20})?\.ogg$/;
  const TIME = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:?\d{2})$/i;

  class ExportError extends Error {}

  // ---- Small readers

  const pageName = (number) => `page-${String(number).padStart(4, "0")}.json`;
  const isObject = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
  // A pattern alone would turn an array or object into a string first, and accept or choke on it.
  const matches = (pattern, value) => typeof value === "string" && pattern.test(value);
  const text = (value) => (typeof value === "string" ? value.trim() : "");

  function isDay(name) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(name)) return false;
    const date = new Date(`${name}T00:00:00Z`);
    return !Number.isNaN(date.getTime()) && date.toISOString().startsWith(name);
  }

  // A time without an offset is refused, because its instant is unknown.
  function instant(value) {
    if (!matches(TIME, value)) return null;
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

  // api_export.py adds no Private marks of its own, and saves the API's responses as received. These flags are
  // honoured in case a response ever has one.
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
      const heading = matches(/^heading[1-3]$/, node.type);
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

  // All the time a day could cover. With no time zone to go by, that is the day anywhere on Earth.
  function wholeDay(day, zone) {
    if (zone) return { start: midnight(day, zone), end: midnight(nextDay(day), zone) };
    const start = Date.parse(`${day}T00:00:00Z`);
    return { start: start - 14 * HOUR, end: start + 36 * HOUR };
  }

  // Whether a recording's window is one the exporter could have asked for on that day, in some time zone.
  function isWindow(start, end, day) {
    const { start: first, end: last } = wholeDay(day, null);
    return Number.isSafeInteger(start) && Number.isSafeInteger(end) && end > start && end - start <= MAX_WINDOW
      && start >= first && end <= last;
  }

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
    const blocked = new Map();  // day -> its zone, for days whose Private times can't be known
    const pages = [];           // the pages to read: { day, path, sha256 or null }
    const expected = new Map(); // day -> how many lifelogs its record promises
    const incomplete = new Set(); // days with a listed page missing

    // 1. The day records, first, because one day's Private stretch can reach into the next day's page.
    for (const [day, names] of [...inside.lifelogs].sort()) {
      const folder = `lifelogs/${day}/`;
      const entry = dayOf(day);
      const present = [...names].filter((name) => PAGE.test(name) && pageName(Number(PAGE.exec(name)[1])) === name).sort();
      const isPage = new Set(present);
      for (const name of names) {
        if (name !== "_complete.json" && !isPage.has(name)) {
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
        mark(`${folder}_complete.json`, "absent", "Without it, this day's text can't be checked.");
        entry.notes.push("This day has no completion record, so its text can't be checked. The export may be unfinished, or a file may be missing.");
        continue;
      }
      const record = await readDayRecord(day, folder);
      entry.zone = record.zone;
      entry.withheld = record.withheld;
      withheld.push(...record.withheld);
      if (record.damage) {
        blocked.set(day, record.zone);
        entry.notes.push(`${record.damage} Nothing from this day is shown, searched or played.`);
      }
      if (!record.pages) {
        for (const name of present) mark(folder + name, "unread", "The day's record is damaged, so this can't be checked or shown.");
        continue;
      }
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

    // The day's record. `damage` says why its Private times can't be known, and then the whole day is withheld.
    // The times that can be read are always returned, because they may cover part of a neighbouring day.
    async function readDayRecord(day, folder) {
      const path = `${folder}_complete.json`;
      const record = { zone: null, withheld: [], damage: "", pages: null, count: 0 };
      const { buffer, why } = await load(path, LIMITS.record);
      let raw = null;
      try {
        if (buffer) raw = JSON.parse(decode(buffer));
      } catch {
        // Reported below.
      }
      if (!isObject(raw)) {
        mark(path, buffer ? "altered" : "unread", why ?? "The day's record isn't one the exporter could have written.");
        record.damage = "This day's record can't be read, so any Private times in it are unknown.";
        return record;
      }
      record.zone = validZone(raw.timezone);
      // Only the website's demo has this.
      if (raw.withheld !== undefined) {
        const stretches = (Array.isArray(raw.withheld) ? raw.withheld : [null])
          .map((s) => (isObject(s) ? { start: instant(s.startTime), end: instant(s.endTime) } : { start: null, end: null }));
        record.withheld = stretches.filter((s) => s.start !== null && s.end !== null && s.end > s.start);
        if (record.withheld.length !== stretches.length) {
          record.damage = "One of this day's Private times can't be read, so it isn't known what to leave out.";
        }
      }
      const sound = raw.day === day && Number.isSafeInteger(raw.lifelogs) && Array.isArray(raw.pages) && raw.pages.length > 0
        && raw.pages.every((page, i) => isObject(page) && page.file === pageName(i + 1) && matches(HEX, page.sha256));
      if (!sound) record.damage ||= "This day's record is damaged, so its Private times can't be relied on.";
      if (record.damage) mark(path, "altered", record.damage);
      else {
        mark(path, "record");
        Object.assign(record, { pages: raw.pages, count: raw.lifelogs });
      }
      return record;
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
      // Nothing from a page is kept unless the whole page can be read, so one bad page costs only itself.
      const kept = [];
      let unusable = 0;
      let raws;
      let more;
      try {
        const body = JSON.parse(decode(buffer));
        raws = body.data.lifelogs;
        more = body.meta?.lifelogs?.nextCursor;
        if (!Array.isArray(raws)) throw new Error();
        for (const raw of raws) {
          if (!isObject(raw)) {
            unusable++;
            continue;
          }
          const title = text(raw.title).slice(0, 4096);
          const lines = saysPrivate(raw) ? null : readLines(raw, title);
          const { id } = raw;
          const start = instant(raw.startTime);
          const end = instant(raw.endTime);
          if (typeof id !== "string" || !id || start === null || end === null || end < start || end - start > MAX_TALK) {
            unusable++;
            if (!lines && !blocked.has(page.day)) {
              blocked.set(page.day, entry.zone);
              entry.notes.push("Something on this day is marked Private at a time that can't be read. Nothing from this day is shown, searched or played.");
            }
            continue;
          }
          if (!lines) {
            const stretch = { start, end: Math.max(end, start + 1) };
            hidden.add(id);
            withheld.push(stretch);
            entry.withheld.push(stretch);
            continue;
          }
          kept.push({ id, day: page.day, title, start, end, lines, checked: page.sha256 !== null,
            updated: instant(raw.updatedAt) ?? 0 });
        }
      } catch {
        spoil("unread", "It isn't a page of lifelogs.");
        continue;
      }
      for (const talk of kept) {
        const other = talks.get(talk.id);
        if (!other || (talk.checked - other.checked || talk.updated - other.updated) > 0) talks.set(talk.id, talk);
      }
      if (page.sha256) mark(page.path, "ok");
      else mark(page.path, "unlisted", "Shown, but there is no fingerprint to check it against.");
      if (found.get(page.day) !== null) found.set(page.day, (found.get(page.day) ?? 0) + raws.length);
      if (!page.sha256 && more && page === pages.findLast((p) => p.day === page.day)) {
        entry.notes.push("The last page here says that more pages follow.");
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
    const zones = [...days.values()].map((d) => d.zone).filter(Boolean);
    const lostDays = [...blocked].map(([day, zone]) => wholeDay(day, zone ?? zones.at(-1)));
    withheld.push(...lostDays);
    for (const talk of talks.values()) {
      if (hidden.has(talk.id) || blocked.has(talk.day)) continue;
      if (!touches(talk, withheld)) dayOf(talk.day).talks.push(talk);
      else if (touches(talk, lostDays)) {
        const note = "A conversation that runs into a day whose Private times can't be read isn't shown.";
        if (!dayOf(talk.day).notes.includes(note)) dayOf(talk.day).notes.push(note);
      }
    }

    // 3. The recordings. Sizes and names now, fingerprints later: there can be many gigabytes.
    // Every line of a day's list is read before any recording is accepted. A recording becomes playable only if
    // everything said about it agrees, so each one has a single window, size and fingerprint.
    const sounds = new Map();   // "start-end" -> { start, end, withheld, files: [newest first] }
    for (const [day, names] of [...inside.audio].sort()) {
      const folder = `audio/${day}/`;
      const entry = dayOf(day);
      const claims = new Map(); // file name -> { versions, usable, saved }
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
          let saved = null;
          try {
            saved = JSON.parse(line);
          } catch {
            // Counted below.
          }
          if (!isObject(saved)) {
            bad++;
            continue;
          }
          const name = matches(AUDIO, saved.file) ? saved.file : null;
          const usable = isWindow(saved.start_ms, saved.end_ms, day) && (saved.status === "empty" ? saved.file === undefined
            : saved.status === "saved" && name !== null && matches(HEX, saved.sha256) && Number.isSafeInteger(saved.bytes));
          if (!usable) bad++;
          if (name === null) continue;
          if (!claims.has(name)) claims.set(name, { versions: new Set(), usable: true, saved });
          const claim = claims.get(name);
          claim.versions.add(JSON.stringify([saved.status, saved.start_ms, saved.end_ms, saved.bytes, saved.sha256]));
          claim.usable &&= usable;
        }
        if (bad) {
          const words = `${bad} ${bad === 1 ? "line" : "lines"} of this day's list of recordings can't be used, so any recording listed there can't be checked or played.`;
          mark(path, "unread", words);
          entry.notes.push(words);
        }
      } else if ([...names].some((name) => AUDIO.test(name))) {
        mark(`${folder}_windows.jsonl`, "missing", "Without this list, the day's recordings can't be checked or played.");
      }
      for (const [name, { versions, usable, saved }] of claims) {
        const path = folder + name;
        if (!names.has(name)) mark(path, "missing", "The day's list of recordings includes it.");
        else if (versions.size > 1) mark(path, "unread", "The day's list describes it in more than one way, so it isn't played.");
        else if (!usable) mark(path, "unread", "Its line in the day's list can't be used, so it isn't played.");
        else if (byPath.get(path).size !== saved.bytes) mark(path, "altered", "Its size is wrong, so it can't be played.");
        else if (saved.bytes > LIMITS.audio) mark(path, "unread", "Too big to read safely.");
        else {
          mark(path, "waiting");
          const key = `${saved.start_ms}-${saved.end_ms}`;
          // A recording that touches a Private stretch can't be played at all, not even the rest of it.
          if (!sounds.has(key)) sounds.set(key, { start: saved.start_ms, end: saved.end_ms, files: [], withheld: overlaps(saved.start_ms, saved.end_ms, withheld) });
          const sound = sounds.get(key);
          sound.withheld ||= blocked.has(day);
          sound.files.unshift({ path, file: byPath.get(path), sha256: saved.sha256 });
        }
      }
      for (const name of names) {
        if (name === "_windows.jsonl" || claims.has(name)) continue;
        mark(folder + name, "extra", AUDIO.test(name) ? "No record of saving it, so it can't be checked or played."
          : name.endsWith(".part") ? "An unfinished write." : "Not part of an export.");
      }
    }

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
      sounds: [...sounds.values()].sort((a, b) => a.start - b.start),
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

  // Finds lines that contain every word, in any order. Resolves to { hits: [{ talk, index }], total, pattern }, with
  // index -1 for a title, or to null if stopped. Pauses every few milliseconds so a big export can't freeze the page.
  async function search(box, query, { limit = 200, stopped = () => false, slice = 12 } = {}) {
    const words = [...new Set(query.trim().split(/\s+/).filter(Boolean))].sort((a, b) => b.length - a.length);
    if (!words.length) return { hits: [], total: 0, pattern: null };
    const escaped = words.map((word) => word.replace(/[\\^$.*+?()[\]{}|/]/g, "\\$&"));
    const tests = escaped.map((word) => new RegExp(word, "iu"));
    const hits = [];
    let total = 0;
    let since = performance.now();
    for (const { talks } of box.days) {
      for (const talk of talks) {
        for (let index = talk.title ? -1 : 0; index < talk.lines.length; index++) {
          if (performance.now() - since > slice) {
            await new Promise((resume) => { setTimeout(resume); });
            if (stopped()) return null;
            since = performance.now();
          }
          const line = talk.lines[index];
          const content = index < 0 ? talk.title : line.speaker ? `${line.speaker}: ${line.text}` : line.text;
          if (tests.every((test) => test.test(content)) && ++total <= limit) hits.push({ talk, index });
        }
      }
    }
    return { hits, total, pattern: new RegExp(escaped.join("|"), "giu") };
  }

  // ---- Days and times

  // The first moment of a day in a time zone. That is midnight, unless the clocks skip it: then it is the moment
  // they jump past it.
  function midnight(day, zone) {
    const format = new Intl.DateTimeFormat("en-US", { timeZone: zone, hourCycle: "h23", year: "numeric", month: "numeric",
      day: "numeric", hour: "numeric", minute: "numeric", second: "numeric" });
    const offset = (time) => {
      const part = Object.fromEntries(format.formatToParts(time).map((p) => [p.type, Number(p.value)]));
      return Date.UTC(part.year, part.month - 1, part.day, part.hour, part.minute, part.second) - time;
    };
    // Midnight by the clocks of the day before and of the day after. They differ only around a clock change, and
    // then the first one that has really reached the day is right.
    const wall = Date.parse(`${day}T00:00:00Z`);
    const [first, second] = [wall - offset(wall - 24 * HOUR), wall - offset(wall + 24 * HOUR)].sort((a, b) => a - b);
    return first + offset(first) >= wall ? first : second;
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
