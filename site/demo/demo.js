// Fetches the made-up export from this website, then opens it in the viewer like any other. This is the only
// script on the site that makes a request, and only the demo page loads it.
"use strict";

(async () => {
  try {
    const get = async (path) => {
      const response = await fetch(path, { cache: "no-cache" });
      if (!response.ok) throw new Error();
      return response;
    };
    const paths = await (await get("files.json")).json();
    KeeperViewer.say("Loading the demo…");
    await KeeperViewer.open(await Promise.all(paths.map(async (path) =>
      ({ path, file: new File([await (await get(`archive/${path}`)).arrayBuffer()], path) }))));
  } catch {
    KeeperViewer.say("The demo couldn't be loaded. It needs to be opened from a website, not from a file.");
  }
})();
