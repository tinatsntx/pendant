// Runs the viewer's reader (site/lifelog/export.js) over folders on disk and prints what it made of them as JSON.
//   node tests/read_export.cjs FOLDER...  < {"search": ["words", ...]}
"use strict";
const fs = require("node:fs");
const path = require("node:path");
const KeeperExport = require("../site/lifelog/export.js");

const { search } = JSON.parse(fs.readFileSync(0, "utf8"));

async function read(folder) {
  const files = fs.readdirSync(folder, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile())
    .map((entry) => {
      const full = path.join(entry.parentPath, entry.name);
      return { path: path.relative(folder, full).split(path.sep).join("/"), file: new Blob([fs.readFileSync(full)]) };
    });
  const box = await KeeperExport.read(files);
  const before = Object.fromEntries([...box.report.values()].map((r) => [r.path, r.state]));
  const sounds = [];
  for (const sound of box.sounds) {
    const buffer = await KeeperExport.openSound(box, sound);
    sounds.push({ start: sound.start, withheld: sound.withheld, bytes: buffer && Buffer.from(buffer).toString("latin1").slice(0, 40) });
  }
  await KeeperExport.checkSound(box);
  return {
    before, sounds, days: box.days,
    report: Object.fromEntries([...box.report.values()].map((r) => [r.path, r.state])),
    speech: box.days.map((day) => KeeperExport.speech(day)),
    search: Object.fromEntries(search.map((words) => {
      const { hits, total, pattern } = KeeperExport.search(box, words);
      return [words, { total, pattern: pattern && pattern.source, titles: hits.map((hit) => hit.talk.title) }];
    })),
  };
}

(async () => {
  const results = [];
  for (const folder of process.argv.slice(2)) {
    results.push(await read(folder).catch((error) => ({ error: error.message, expected: error instanceof KeeperExport.ExportError })));
  }
  const springForward = KeeperExport.midnight("2026-03-09", "America/Chicago") - KeeperExport.midnight("2026-03-08", "America/Chicago");
  process.stdout.write(JSON.stringify({ results, springForward, polluted: {}.polluted === true }));
})();
