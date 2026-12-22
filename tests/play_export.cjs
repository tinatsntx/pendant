// Runs the viewer's page script (site/lifelog/view.js) with a stand-in for the page, and prints what the player did
// when one recording plays, the next one fails, and the first is chosen again.
"use strict";
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const { createHash } = require("node:crypto");

// Just enough of an element for view.js.
class Element {
  constructor(tag) {
    Object.assign(this, { tag, className: "", children: [], heard: {}, style: {}, value: "", hidden: false });
    this.classList = { add() {}, remove() {} };
  }
  append(...items) {
    for (const item of items.flatMap((i) => (i.tag === "fragment" ? i.children : [i]))) {
      if (item instanceof Element) item.parent = this;
      this.children.push(item);
    }
  }
  replaceChildren(...items) { this.children = []; this.append(...items); }
  replaceWith(item) { this.parent.children[this.parent.children.indexOf(this)] = item; item.parent = this.parent; }
  setAttribute(name, value) { if (name === "class") this.className = value; else this[name] = value === "" ? true : value; }
  removeAttribute(name) { this[name] = ""; }
  addEventListener(name, run) { (this.heard[name] ??= []).push(run); }
  removeEventListener(name, run) { this.heard[name] = this.heard[name].filter((other) => other !== run); }
  tell(name) { for (const run of this.heard[name] ?? []) run({}); }
  querySelectorAll(selector) {
    const [tag, name] = selector.split(".");
    return this.children.filter((c) => c instanceof Element).flatMap((c) =>
      [...((!tag || c.tag === tag) && c.className.split(" ").includes(name) ? [c] : []), ...c.querySelectorAll(selector)]);
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
  get textContent() { return this.children.map((c) => c.textContent ?? c).join(""); }
  set textContent(words) { this.children = [words]; }
}

const START = Date.parse("2026-10-03T08:00:00Z");
const settle = () => new Promise((resume) => { setTimeout(resume, 20); });

// Two recordings, a line in each, and no lifelog fingerprints. `held` keeps the first check waiting.
function folder(held) {
  const files = [];
  const add = (name, words, read) => files.push({ path: name, file: { size: words.length, arrayBuffer: read ?? (() => new Blob([words]).arrayBuffer()) } });
  const lines = [8, 10].map((hour) => ({ type: "paragraph", content: `at ${hour}`, startTime: `2026-10-03T${String(hour).padStart(2, "0")}:30:00Z` }));
  add("lifelogs/2026-10-03/page-0001.json", JSON.stringify({ data: { lifelogs: [{ id: "a", title: "A",
    startTime: "2026-10-03T08:00:00Z", endTime: "2026-10-03T12:00:00Z", contents: lines }] } }));
  const rows = [];
  const sounds = ["0800-1000.ogg", "1000-1200.ogg"].map((file, i) => {
    const words = `OggS ${i}`;
    rows.push(JSON.stringify({ start_ms: START + i * 7200000, end_ms: START + (i + 1) * 7200000, status: "saved", file,
      bytes: words.length, sha256: createHash("sha256").update(words).digest("hex") }));
    const sound = { read: () => new Blob([words]).arrayBuffer() };
    add(`audio/2026-10-03/${file}`, words, async () => { await held; return sound.read(); });
    return sound;
  });
  add("audio/2026-10-03/_windows.jsonl", rows.join("\n"));
  return { files, sounds };
}

async function run(failure) {
  const page = new Map();
  const made = [];
  const revoked = [];
  const get = (id) => page.get(id) ?? page.set(id, new Element(id)).get(id);
  const audio = Object.assign(get("audio"), { duration: 7200, on: false, canPlayType: () => "maybe", load() {},
    pause() { this.on = false; }, async play() { this.on = Boolean(this.src); } });
  let src = "";
  Object.defineProperty(audio, "src", { get: () => src, set(url) { src = url; if (url) setTimeout(() => audio.tell("loadedmetadata")); } });
  const context = vm.createContext({ Blob, TextDecoder, performance, crypto, console, setTimeout, clearTimeout,
    URL: { createObjectURL: () => `blob:${made.push(0)}`, revokeObjectURL: (url) => revoked.push(url) },
    document: { getElementById: get, createElement: (tag) => new Element(tag), addEventListener() {},
      createDocumentFragment: () => new Element("fragment"), createTextNode: (words) => words } });
  const source = (name) => fs.readFileSync(path.join(__dirname, "../site/lifelog", name), "utf8");
  vm.runInContext(`${source("export.js")}\n${source("view.js")}\nglobalThis.viewer = KeeperViewer;`, context);

  let release;
  const { files, sounds } = folder(new Promise((resume) => { release = resume; }));
  const opened = context.viewer.open(files);
  await settle();
  const checking = get("checks").textContent;
  release();
  await opened;
  const checked = get("checks").textContent;

  const state = () => ({ src, playing: audio.on, revoked: [...revoked] });
  const click = async (index) => {
    get("day").querySelectorAll("button.play")[index].tell("click");
    await settle();
    return state();
  };
  const first = await click(0);
  sounds[1].read = failure === "altered" ? () => new Blob(["OggS !"]).arrayBuffer() : () => Promise.reject(new Error("gone"));
  const failed = await click(1);
  const message = get("playing").textContent;
  const again = await click(0);
  return { checking, checked, first, failed, message, again };
}

(async () => {
  const [altered, unread] = await Promise.all([run("altered"), run("unread")]);
  process.stdout.write(JSON.stringify({ checking: altered.checking, checked: altered.checked, altered, unread }));
})();
