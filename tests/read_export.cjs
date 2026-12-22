// Runs the viewer's reader (site/lifelog/export.js) over folders on disk and prints what it made of them as JSON.
//   node tests/read_export.cjs FOLDER...  < {"search": ["words", ...]}
"use strict";
const fs = require("node:fs");
const path = require("node:path");
const KeeperExport = require("../site/lifelog/export.js");

const { search } = JSON.parse(fs.readFileSync(0, "utf8"));

async function load(folder) {
  const files = fs.readdirSync(folder, { recursive: true, withFileTypes: true }).filter((entry) => entry.isFile())
    .map((entry) => {
      const full = path.join(entry.parentPath, entry.name);
      return { path: path.relative(folder, full).split(path.sep).join("/"), file: new Blob([fs.readFileSync(full)]) };
    });
  return KeeperExport.read(files);
}

async function read(folder) {
  const box = await load(folder);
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
    search: Object.fromEntries(await Promise.all(search.map(async (words) => {
      const { hits, total, pattern } = await KeeperExport.search(box, words);
      return [words, { total, pattern: pattern && pattern.source, titles: hits.map((hit) => hit.talk.title) }];
    }))),
  };
}

(async () => {
  const results = [];
  for (const folder of process.argv.slice(2)) {
    results.push(await read(folder).catch((error) => ({ error: error.message, expected: error instanceof KeeperExport.ExportError })));
  }
  // With no time allowed, a search pauses after every line, and gives up at the first pause it is stopped at.
  const demo = await load(process.argv[2]);
  const stopped = await KeeperExport.search(demo, "e", { slice: -1, stopped: () => true });
  const paused = (await KeeperExport.search(demo, "e", { slice: -1 })).total;
  const straight = (await KeeperExport.search(demo, "e")).total;
  const days = Object.fromEntries([["2026-03-08", "America/Chicago"], ["2026-11-01", "America/Chicago"],
    ["2026-09-05", "America/Santiago"], ["2026-09-06", "America/Santiago"], ["2026-09-07", "America/Santiago"],
    ["2026-04-04", "America/Santiago"], ["2026-04-05", "America/Santiago"], ["2026-11-01", "America/Havana"],
    ["2026-10-03", "Asia/Kolkata"], ["2026-10-03", "Pacific/Kiritimati"]].map(([day, zone]) => {
    const { start, end, bins } = KeeperExport.speech({ day, zone, talks: [] });
    return [`${day} ${zone}`, [new Date(start).toISOString().slice(0, 16), (end - start) / 3600000, bins.length]];
  }));
  process.stdout.write(JSON.stringify({ results, stopped, paused, straight, days, polluted: {}.polluted === true }));
})();
