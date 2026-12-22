// Draws the viewer. Everything from an export reaches the page as text, through el() and textContent: no HTML is
// ever built from it, and no link, style or handler is made from it. The page's content security policy refuses
// both HTML strings and network requests as well.
"use strict";

const KeeperViewer = (() => {
  const $ = (id) => document.getElementById(id);
  const HOUR = 3600000;
  const BAD = ["altered", "missing", "extra", "unread"];
  const LABELS = {
    altered: "Altered", missing: "Missing", extra: "Extra, not in the export's lists", unread: "Couldn't be checked",
    unlisted: "Shown but not checked", waiting: "Waiting to be checked", ok: "Matches its fingerprint",
    record: "The export's own records, which have no fingerprint", absent: "No completion record",
  };

  let box = null;       // the open export
  let day = null;       // the day on screen
  let turn = 0;         // goes up when an export is opened or closed, so older work stops
  let playing = null;   // { sound, url }
  let playTurn = 0;
  let searchTurn = 0;
  let progress = null;  // the line of the report that says how far the check has got

  // ---- Building blocks

  // attributes are fixed names written in this file. Text and children become text nodes or elements.
  function el(tag, attributes = {}, ...children) {
    const node = document.createElement(tag);
    for (const [name, value] of Object.entries(attributes)) {
      if (name === "click") node.addEventListener("click", value);
      else if (value === true) node.setAttribute(name, "");
      else if (value !== false && value !== null) node.setAttribute(name, value);
    }
    node.append(...children.flat().filter((child) => child !== null && child !== ""));
    return node;
  }

  const plural = (count, one, many = `${one}s`) => `${count.toLocaleString("en-US")} ${count === 1 ? one : many}`;

  const formats = new Map();
  function format(time, zone, options) {
    const key = zone + JSON.stringify(options);
    if (!formats.has(key)) formats.set(key, new Intl.DateTimeFormat("en-US", { timeZone: zone, ...options }));
    return formats.get(key).format(time);
  }
  const clock = (time, zone) => format(time, zone, { hour: "numeric", minute: "2-digit" });
  const clockSeconds = (time, zone) => format(time, zone, { hour: "numeric", minute: "2-digit", second: "2-digit" });
  const dayName = (name, options = { weekday: "long", month: "long", day: "numeric", year: "numeric" }) =>
    format(Date.parse(`${name}T00:00:00Z`), "UTC", options);

  // File names can hold invisible characters that reorder or hide text. Show those as codes.
  const showName = (path) => path.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu,
    (character) => `\\u{${character.codePointAt(0).toString(16)}}`);

  const short = (words, limit) => (words.length > limit ? `${words.slice(0, limit)}…` : words);

  // Text with its matches highlighted, up to fifty of them. Long text is cut to the part around the first match.
  function marked(words, pattern) {
    if (!pattern) return [short(words, 300)];
    if (words.length > 1000) {
      const from = Math.max(words.search(pattern) - 300, 0);
      words = `${from ? "…" : ""}${short(words.slice(from), 1000)}`;
    }
    const parts = [];
    let at = 0;
    for (const match of words.matchAll(pattern)) {
      if (parts.length >= 100) break;
      parts.push(words.slice(at, match.index), el("mark", {}, match[0]));
      at = match.index + match[0].length;
    }
    return [...parts, words.slice(at)];
  }

  // A very long line starts short and grows when asked, so one line can't hold up the page.
  function longText(words) {
    let shown = 4000;
    if (words.length <= shown) return [words];
    const node = document.createTextNode(words.slice(0, shown));
    const left = () => `Show more of this line (${plural(words.length - shown, "character")} left)`;
    const more = el("button", { type: "button", class: "quiet more", click: () => {
      node.appendData(words.slice(shown, shown + 20000));
      shown += 20000;
      if (shown >= words.length) more.remove();
      else more.textContent = left();
    } }, left());
    return [node, more];
  }

  // Adds items to a list a few hundred at a time, with a button for the rest. show(n) makes sure n are there.
  function paged(list, items, draw, step) {
    let shown = 0;
    const more = el("button", { type: "button", class: "quiet more", click: () => show(shown + step) });
    function show(count) {
      for (; shown < Math.min(count, items.length); shown++) list.append(draw(items[shown]));
      more.hidden = shown >= items.length;
      more.textContent = `Show more (${(items.length - shown).toLocaleString("en-US")} left)`;
    }
    return { more, show, start: () => show(Math.max(shown, step)) };
  }

  // Runs at most a few times a second, however often it is called.
  function throttled(run, gap = 200) {
    let last = -Infinity;
    return (...values) => {
      if (performance.now() - last < gap) return;
      last = performance.now();
      run(...values);
    };
  }

  const unchecked = () => el("span", { class: "unchecked" }, "not checked");

  function say(message) {
    $("status").textContent = message;
  }

  // ---- Opening and closing

  async function open(files) {
    close();
    const mine = turn;
    say("Reading the export…");
    try {
      if (!globalThis.crypto?.subtle) throw new KeeperExport.ExportError("This page needs a secure (https) address to check files.");
      const opened = await KeeperExport.read(files, {
        onProgress: throttled((done, total) => { if (mine === turn) say(`Checking pages: ${done + 1} of ${total}…`); }),
      });
      if (mine !== turn) return;
      box = opened;
    } catch (error) {
      if (mine !== turn) return;
      if (!(error instanceof KeeperExport.ExportError)) console.error("The export could not be opened:", error?.name);
      say(error instanceof KeeperExport.ExportError ? error.message : "That folder couldn't be opened.");
      return;
    }
    $("viewer").hidden = false;
    if ($("opener")) $("opener").hidden = true;
    const spoken = box.days.filter((d) => d.talks.length || d.withheld.length);
    fillMonths();
    showDay((spoken.at(-1) ?? box.days.at(-1)).day);
    say(`Opened ${plural(box.days.length, "day")}.`);
    drawChecks();
    await KeeperExport.checkSound(box, {
      stopped: () => mine !== turn,
      onProgress: throttled((done, total) => {
        if (mine !== turn) return;
        progress.hidden = false;
        progress.textContent = `Checking recordings: ${done + 1} of ${total}…`;
      }),
    });
    if (mine !== turn) return;
    drawChecks();
    drawCalendar();
    refreshSound();
  }

  function close() {
    turn++;
    stopSearch();
    box = null;
    day = null;
    stopSound();
    $("viewer").hidden = true;
    for (const id of ["checks", "calendar", "day", "results", "months"]) $(id).replaceChildren();
    $("search").value = "";
    if ($("opener")) $("opener").hidden = false;
    say("");
  }

  // ---- The check

  // Draws the whole report. Its progress line can then change without drawing it all again.
  function drawChecks() {
    const groups = new Map(Object.keys(LABELS).map((state) => [state, []]));
    for (const item of box.report.values()) groups.get(item.state).push(item);
    const count = (state) => groups.get(state).length;
    const bad = BAD.filter(count);
    const list = (state) => {
      const items = groups.get(state);
      return [
        el("h3", {}, `${LABELS[state]} (${items.length.toLocaleString("en-US")})`),
        el("ul", { class: "files" }, items.slice(0, 200).map((item) =>
          el("li", {}, el("code", {}, showName(item.path)), item.why ? ` ${item.why}` : ""))),
        items.length > 200 ? el("p", {}, `And ${plural(items.length - 200, "more file")}.`) : null,
      ];
    };
    const summary = bad.length
      ? el("p", { class: "verdict" }, el("strong", {}, "This export has files that don't check out: "),
        `${bad.map((state) => `${count(state).toLocaleString("en-US")} ${{ altered: "altered", missing: "missing", extra: "extra", unread: "couldn't be checked" }[state]}`).join(", ")}.`,
        " Those files aren't shown or played.")
      : el("p", { class: "verdict" }, el("strong", {}, !count("ok") && count("waiting") ? "Still checking this export's recordings."
        : !count("ok") ? "Nothing in this export has a fingerprint to check."
        : count("unlisted") ? `${plural(count("ok"), "file")} checked, and each matches the export's own records.`
          : `${plural(count("ok"), "file")} checked, and every one matches the export's own records.`));
    const rest = ["unlisted", "absent", "waiting", "ok", "record"].filter(count);
    const wasOpen = $("checks").querySelector("details.every")?.open;
    const every = el("details", { class: "every" }, el("summary", {}, `Every file (${box.report.size.toLocaleString("en-US")})`),
      rest.flatMap(list));
    every.open = Boolean(wasOpen);
    $("checks").className = bad.length ? "checks warning" : "checks";
    progress = el("p", { class: "soft", hidden: true });
    $("checks").replaceChildren(summary,
      ...(count("unlisted") ? [el("p", {}, el("strong", {}, `${plural(count("unlisted"), "page")} can't be checked. `),
        `${plural(count("absent"), "day")} ${count("absent") === 1 ? "has" : "have"} no completion record. The export may be unfinished, or a file may be missing. The text is shown, marked “not checked”.`)] : []),
      progress, ...bad.flatMap(list).filter(Boolean), every);
  }

  // ---- The calendar

  const monthOf = (name) => name.slice(0, 7);

  function fillMonths() {
    const months = [...new Set(box.days.map((d) => monthOf(d.day)))];
    $("months").replaceChildren(...months.map((month) =>
      el("option", { value: month }, dayName(`${month}-01`, { month: "long", year: "numeric" }))));
  }

  function drawCalendar() {
    const month = $("months").value;
    const known = new Map(box.days.map((d) => [d.day, d]));
    const troubled = new Set([...box.report.values()].filter((r) => BAD.includes(r.state)).map((r) => r.path.split("/")[1]));
    const head = el("tr", {}, ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"].map((name) => el("th", { scope: "col" }, name)));
    const rows = [];
    let date = `${month}-01`;
    date = KeeperExport.nextDay(date, -new Date(`${date}T00:00:00Z`).getUTCDay());
    do {
      const row = el("tr");
      for (let i = 0; i < 7; i++, date = KeeperExport.nextDay(date)) {
        const entry = known.get(date);
        const number = String(Number(date.slice(8)));
        if (monthOf(date) !== month) row.append(el("td"));
        else if (!entry) row.append(el("td", {}, el("span", {}, number)));
        else {
          const talks = entry.talks.length;
          const name = date;
          row.append(el("td", {}, el("button", {
            type: "button", "data-level": talks === 0 ? 0 : talks < 3 ? 1 : talks < 6 ? 2 : talks < 10 ? 3 : 4,
            "aria-current": name === day ? "date" : null,
            "aria-label": `${dayName(name)}, ${plural(talks, "conversation")}${troubled.has(name) ? ", has files that don't check out" : ""}`,
            click: () => { $("search").value = ""; showDay(name, true); },
          }, number, troubled.has(name) ? el("span", { class: "flag", "aria-hidden": "true" }, "!") : null)));
        }
      }
      rows.push(row);
    } while (monthOf(date) === month);
    $("calendar").replaceChildren(el("thead", {}, head), el("tbody", {}, rows));
  }

  // ---- A day

  let drawn = new Map();              // conversation on screen -> { node, list, pages }
  let reach = () => {};               // draws the day down to a conversation
  const timed = new WeakMap();        // play button -> { line, entry }

  function showDay(name, focus = false) {
    day = name;
    stopSearch();
    drawn = new Map();
    const at = box.days.findIndex((d) => d.day === name);
    const entry = box.days[at];
    $("months").value = monthOf(name);
    drawCalendar();
    $("results").hidden = true;
    $("day").hidden = false;

    const step = (other, words) => el("button", { type: "button", class: "quiet", disabled: !other,
      click: () => showDay(other.day, true) }, words);
    const title = el("h2", { tabindex: "-1" }, dayName(name));
    const items = [
      ...entry.talks.map((talk) => ({ talk, start: talk.start, draw: () => card(talk, entry, expand) })),
      ...entry.withheld.map((stretch) => ({ start: stretch.start, draw: () => el("div", { class: "card withheld" },
        el("h4", {}, "Private"), el("p", {}, el("span", { class: "time" }, `${clock(stretch.start, entry.zone)} to ${clock(stretch.end, entry.zone)}`),
          " Withheld. Nothing said in this stretch is shown, searched or played.")) })),
    ].sort((a, b) => a.start - b.start);
    const expand = entry.talks.reduce((sum, talk) => sum + talk.lines.length, 0) <= 200;
    const part = (time) => {
      const hour = Number(format(time, entry.zone, { hour: "numeric", hourCycle: "h23" }));
      return hour < 5 ? "Night" : hour < 12 ? "Morning" : hour < 17 ? "Afternoon" : "Evening";
    };
    let heading = "";
    for (const item of items) {
      if (part(item.start) !== heading) item.heading = heading = part(item.start);
    }
    const cards = el("div");
    const pages = paged(cards, items, (item) => {
      const group = document.createDocumentFragment();
      if (item.heading) group.append(el("h3", {}, item.heading));
      group.append(item.draw());
      return group;
    }, 100);
    pages.start();
    reach = (talk) => pages.show(items.findIndex((item) => item.talk === talk) + 1);
    $("day").replaceChildren(
      el("div", { class: "dayhead" }, title, el("div", { class: "steps-row" },
        step(box.days[at - 1], "← Earlier"), step(box.days[at + 1], "Later →"))),
      el("p", { class: "soft" }, `Times are in ${entry.zone}${entry.zoneKnown ? "" : ", this computer's time zone, because the export doesn't name one"}.`),
      ...entry.notes.map((note) => el("p", { class: "note" }, note)),
      strip(entry),
      cards, pages.more, items.length ? "" : el("p", {}, "There are no conversations to show for this day."));
    if (focus) title.focus();
  }

  function strip(entry) {
    const { start, end, size, bins } = KeeperExport.speech(entry);
    const span = end - start;
    const top = Math.max(...bins);
    const total = bins.reduce((a, b) => a + b, 0);
    const place = (node, from, to) => {
      const left = Math.max(from, start), right = Math.min(to, end);
      node.style.left = `${((left - start) / span) * 100}%`;
      node.style.width = `${(Math.max(right - left, 0) / span) * 100}%`;
      return node;
    };
    const near = (stretches) => stretches.filter((s) => s.start < end && s.end > start);
    const plot = el("div", { class: "plot" });
    for (const stretch of near(entry.withheld)) plot.append(place(el("div", { class: "private" }), stretch.start, stretch.end));
    bins.forEach((seconds, i) => {
      if (!seconds) return;
      const bar = place(el("div", { class: "bar" }), start + i * size, start + (i + 1) * size);
      bar.style.height = `${Math.max((seconds / top) * 100, 6)}%`;
      plot.append(bar);
    });
    for (const sound of near(box.sounds.filter((s) => KeeperExport.playable(box, s)))) {
      plot.append(place(el("div", { class: "sound" }), sound.start, sound.end));
    }
    const tip = el("div", { class: "tip", hidden: true });
    plot.append(tip);
    const timeAt = (event) => {
      const area = plot.getBoundingClientRect();
      return start + Math.min(Math.max((event.clientX - area.left) / area.width, 0), 0.9999) * span;
    };
    plot.addEventListener("pointermove", (event) => {
      const time = timeAt(event);
      const bin = Math.floor((time - start) / size);
      const hidden = entry.withheld.some((s) => time >= s.start && time < s.end);
      tip.textContent = `${clock(start + bin * size, entry.zone)}: ${hidden ? "Private, withheld" : bins[bin] ? `${Math.max(1, Math.round(bins[bin]))} s of speech` : "no speech"}`;
      tip.hidden = false;
      const at = (time - start) / span;
      tip.style.left = `${at * 100}%`;
      tip.style.transform = `translateX(-${at * 100}%)`;
    });
    plot.addEventListener("pointerleave", () => { tip.hidden = true; });
    plot.addEventListener("click", (event) => {
      const time = timeAt(event);
      const gap = (talk) => Math.max(talk.start - time, time - talk.end, 0);
      const nearest = entry.talks.toSorted((a, b) => gap(a) - gap(b))[0];
      if (nearest) goTo(nearest, -1);
    });
    const hours = el("div", { class: "hours", "aria-hidden": "true" });
    for (let time = start; time <= end; time += 6 * HOUR) {
      const label = el("span", {}, format(Math.min(time, end), entry.zone, { hour: "numeric" }));
      const at = (time - start) / span;
      label.style.left = `${at * 100}%`;
      label.style.transform = `translateX(-${at * 100}%)`;
      hours.append(label);
    }
    const long = total >= 60 ? plural(Math.round(total / 60), "minute") : plural(Math.round(total), "second");
    return el("figure", { class: "strip" },
      el("figcaption", {}, el("strong", {}, "When there was speech. "),
        total ? `About ${long} in all. Each bar is five minutes; the tallest has ${plural(Math.round(top), "second")} of speech. Click the strip to jump to a conversation.`
          : "There is no timed speech to draw for this day."),
      plot, hours,
      el("ul", { class: "legend" }, el("li", {}, el("i", { class: "bar" }), "Speech"),
        el("li", {}, el("i", { class: "sound" }), "A recording covers this time"),
        entry.withheld.length ? el("li", {}, el("i", { class: "private" }), "Private, withheld") : null));
  }

  function card(talk, entry, expand) {
    const speakers = [...new Set(talk.lines.map((line) => line.speaker).filter(Boolean))];
    const lines = talk.lines.filter((line) => !line.heading).length;
    const list = el("ol", { class: "lines" });
    const pages = paged(list, talk.lines, (line) => lineRow(line, entry), 200);
    pages.more.hidden = true;
    const node = el("details", { class: "card" },
      el("summary", {}, el("span", { class: "time" }, clock(talk.start, entry.zone)), el("h4", {}, short(talk.title, 300) || "Untitled"),
        el("span", { class: "soft" }, [speakers.slice(0, 4).map((name) => short(name, 60)).join(", ")
          + (speakers.length > 4 ? ` and ${speakers.length - 4} more` : ""), plural(lines, "line")].filter(Boolean).join(" · ")),
        talk.checked ? null : unchecked()),
      list, pages.more);
    node.addEventListener("toggle", () => { if (node.open) pages.start(); });
    if (expand) {
      node.open = true;
      pages.start();
    }
    drawn.set(talk, { node, list, pages });
    return node;
  }

  function lineRow(line, entry) {
    if (line.heading) return el("li", { class: "heading" }, longText(line.text));
    return el("li", {}, timeMark(line, entry), el("div", { class: "words" },
      line.speaker ? el("strong", {}, `${line.speaker}: `) : null, longText(line.text)));
  }

  // A play button when a recording covers the moment, otherwise just the time.
  function timeMark(line, entry) {
    if (line.start === null) return el("span", { class: "time" });
    const time = clockSeconds(line.start, entry.zone);
    if (!KeeperExport.soundAt(box, line.start)) return el("span", { class: "time" }, time);
    const button = el("button", { type: "button", class: "play", "aria-label": `Play from ${time}`, click: () => play(line.start, entry.zone) },
      el("span", { "aria-hidden": "true" }, "▶"), ` ${time}`);
    timed.set(button, { line, entry });
    return button;
  }

  // Once recordings are checked, takes the play buttons and the strip's marks away from any that turned out bad.
  function refreshSound() {
    for (const button of $("day").querySelectorAll(".play")) {
      const { line, entry } = timed.get(button);
      if (!KeeperExport.soundAt(box, line.start)) button.replaceWith(timeMark(line, entry));
    }
    $("day").querySelector(".strip").replaceWith(strip(box.days.find((d) => d.day === day)));
  }

  function goTo(talk, index) {
    if (day !== talk.day || $("day").hidden) showDay(talk.day);
    reach(talk);
    const { node, list, pages } = drawn.get(talk);
    pages.start();
    pages.show(index + 1);
    node.open = true;
    for (const old of $("day").querySelectorAll(".here")) old.classList.remove("here");
    const target = index < 0 ? node : list.children[index];
    target.classList.add("here");
    target.scrollIntoView({ block: "center" });
    (target.querySelector("button, summary") ?? target).focus({ preventScroll: true });
  }

  // ---- Search

  function stopSearch() {
    searchTurn++;
    if ($("status").textContent === "Searching…") say("");
  }

  async function showResults() {
    stopSearch();
    const mine = searchTurn;
    const stopped = () => mine !== searchTurn;
    const slow = setTimeout(() => { if (!stopped()) say("Searching…"); }, 300);
    const found = await KeeperExport.search(box, $("search").value, { stopped });
    clearTimeout(slow);
    if (!found || stopped()) return;
    if ($("status").textContent === "Searching…") say("");
    const { hits, total, pattern } = found;
    if (!pattern) {
      $("results").hidden = true;
      $("day").hidden = false;
      return;
    }
    $("day").hidden = true;
    $("results").hidden = false;
    const row = (line, class_, highlight) => (line ? el("p", { class: class_ },
      line.speaker ? el("strong", {}, marked(`${line.speaker}: `, highlight)) : null, marked(line.text, highlight)) : null);
    $("results").replaceChildren(
      el("h2", {}, total ? plural(total, "match", "matches") : "No matches"),
      el("p", { class: "soft" }, total > hits.length ? `Showing the first ${hits.length}. Add a word to narrow it down.`
        : "Finds lines that contain every word you type. Text that wasn't shown isn't searched."),
      ...hits.map(({ talk, index }) => {
        const zone = box.days.find((d) => d.day === talk.day).zone;
        const line = index < 0 ? null : talk.lines[index];
        return el("article", { class: "card hit" },
          el("p", { class: "soft" }, `${dayName(talk.day, { weekday: "short", month: "short", day: "numeric", year: "numeric" })}, ${clock(line?.start ?? talk.start, zone)}`,
            talk.checked ? null : unchecked()),
          el("h3", {}, index < 0 ? marked(talk.title, pattern) : short(talk.title, 300) || "Untitled"),
          row(talk.lines[index - 1], "context", null), row(line, "found", pattern), row(talk.lines[index + 1], "context", null),
          el("button", { type: "button", class: "quiet", click: () => { $("search").value = ""; goTo(talk, index); } }, "Open the conversation"));
      }));
  }

  // ---- Sound

  function stopSound() {
    playTurn++;
    const audio = $("audio");
    audio.pause();
    audio.removeAttribute("src");
    audio.load();
    if (playing) URL.revokeObjectURL(playing.url);
    playing = null;
    $("player").hidden = true;
  }

  async function play(time, zone) {
    const audio = $("audio");
    const words = $("playing");
    const sound = KeeperExport.soundAt(box, time);
    const mine = ++playTurn;
    $("player").hidden = false;
    if (!sound) {
      words.textContent = "That recording can't be played. See the check at the top.";
      return;
    }
    if (!audio.canPlayType('audio/ogg; codecs="opus"')) {
      words.textContent = "This browser can't play Ogg Opus, the format of these recordings. Current Chrome, Edge and Firefox can.";
      return;
    }
    if (playing?.sound !== sound) {
      words.textContent = "Checking the recording…";
      audio.pause();
      const buffer = await KeeperExport.openSound(box, sound);
      if (mine !== playTurn) return;
      if (!buffer) {
        audio.removeAttribute("src");
        audio.load();
        if (playing) URL.revokeObjectURL(playing.url);
        playing = null;
        const altered = sound.files.some((item) => box.report.get(item.path).state === "altered");
        words.textContent = altered ? "That recording doesn't match its fingerprint, so it won't be played."
          : "That recording couldn't be read. It may have been moved or changed since you opened the folder.";
        drawChecks();
        refreshSound();
        return;
      }
      if (playing) URL.revokeObjectURL(playing.url);
      playing = { sound, url: URL.createObjectURL(new Blob([buffer], { type: "audio/ogg" })) };
      audio.src = playing.url;
      const ready = await new Promise((resolve) => {
        const finish = (good) => () => {
          audio.removeEventListener("loadedmetadata", loaded);
          audio.removeEventListener("error", failed);
          resolve(good);
        };
        const loaded = finish(true), failed = finish(false);
        audio.addEventListener("loadedmetadata", loaded);
        audio.addEventListener("error", failed);
      });
      if (mine !== playTurn) return;
      if (!ready) {
        URL.revokeObjectURL(playing.url);
        playing = null;
        words.textContent = "The file matches its fingerprint, but this browser couldn't play it.";
        return;
      }
    }
    const offset = (time - sound.start) / 1000;
    const stretch = `${clock(sound.start, zone)} to ${clock(sound.end, zone)}`;
    if (offset >= audio.duration) {
      audio.pause();
      words.textContent = `The ${stretch} recording ends before ${clockSeconds(time, zone)}. You can still play it from the start.`;
      return;
    }
    audio.currentTime = offset;
    words.textContent = `From ${clockSeconds(time, zone)}, in the ${stretch} recording. Counted from the start of the recording, so it can be a little off.`;
    try {
      await audio.play();
    } catch {
      if (mine === playTurn) words.textContent = `Ready at ${clockSeconds(time, zone)}. Press play.`;
    }
  }

  // ---- Choosing a folder

  // Drops the chosen folder's own name, so paths start inside it.
  const fromPicker = (list) => [...list].map((file) => ({ path: file.webkitRelativePath.split("/").slice(1).join("/"), file }));

  async function fromDrop(items) {
    const roots = [...items].map((item) => item.webkitGetAsEntry?.()).filter(Boolean);
    if (roots.length !== 1 || !roots[0].isDirectory) return null;
    const files = [];
    const folders = [{ entry: roots[0], path: "" }];
    while (folders.length) {
      const { entry, path } = folders.pop();
      const reader = entry.createReader();
      for (;;) {
        const batch = await new Promise((resolve, reject) => reader.readEntries(resolve, reject));
        if (!batch.length) break;
        for (const child of batch) {
          if (child.isDirectory) folders.push({ entry: child, path: `${path}${child.name}/` });
          else files.push({ path: path + child.name, file: await new Promise((resolve, reject) => child.file(resolve, reject)) });
        }
      }
    }
    return files;
  }

  function start() {
    const picker = $("folder");
    if (picker) {
      if (!("webkitdirectory" in picker)) say("This browser can't open folders. Use Chrome, Edge or Firefox on a computer.");
      picker.addEventListener("change", () => {
        const files = fromPicker(picker.files);
        picker.value = "";
        if (files.length) open(files);
      });
      // The whole page takes drops, so a near miss doesn't make the browser leave the page to open a file.
      document.addEventListener("dragover", (event) => event.preventDefault());
      document.addEventListener("drop", async (event) => {
        event.preventDefault();
        try {
          const files = await fromDrop(event.dataTransfer.items);
          if (files) await open(files);
          else say("Drop one folder: the one that contains “lifelogs” and “audio”.");
        } catch {
          say("That folder couldn't be read. Try the button instead.");
        }
      });
      $("close").addEventListener("click", () => { close(); picker.focus(); });
    }
    let wait = 0;
    $("search").addEventListener("input", () => {
      clearTimeout(wait);
      wait = setTimeout(() => { if (box) showResults(); }, 150);
    });
    $("months").addEventListener("change", drawCalendar);
    $("stop").addEventListener("click", stopSound);
  }

  start();
  return { open, say };
})();
