// Write a private copy of the controller's admin config with a host-reachable URL.
"use strict";
const fs = require("node:fs");

function writeAtomic(file, data) {
  const tmp = file + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(data, null, "\t"), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

const [mode, input, output, url] = process.argv.slice(2);
if (mode === "derive" && input && output && url) {
  const data = JSON.parse(fs.readFileSync(input, "utf8"));
  if (typeof data["ctl.controller_token"] !== "string") throw new Error("Missing ctl.controller_token");
  data["ctl.controller_url"] = url;
  writeAtomic(output, data);
} else {
  console.error("Usage: ctl-config.cjs derive IN OUT CONTROLLER_URL");
  process.exit(2);
}
