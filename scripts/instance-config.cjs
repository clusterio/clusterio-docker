// Reads a seeded instance.json for seed-instances.sh.
//   auto-start FILE   prints the value of instance.auto_start (true or false), nothing when it
//                     is not set; exit 1 with the reason when the file can't be used
//   settings FILE     prints the other settings to apply as NAME NUL VALUE NUL, in file order
"use strict";
const fs = require("node:fs");

// Settings that belong to one cluster or are set at runtime. instance.auto_start is applied
// separately, once the saves have arrived.
const NOT_APPLIED = new Set([
  "instance.id", "instance.name", "instance.assigned_host", "instance.auto_start",
  "factorio.host_assigned_game_port", "factorio.rcon_port", "factorio.rcon_password",
  "factorio.mod_pack_id", "_warning",
]);

function parse(buffer) {
  // Windows PowerShell 5.1 writes UTF-16 when a command's output is redirected to a file.
  const text = buffer[0] === 0xff && buffer[1] === 0xfe ? buffer.toString("utf16le") : buffer.toString("utf8");
  const config = JSON.parse(text.replace(/^\uFEFF/, ""));
  if (config === null || typeof config !== "object" || Array.isArray(config))
    throw new Error("expected an object with settings, such as {\"instance.auto_start\": true}");
  const autoStart = config["instance.auto_start"] ?? undefined;
  if (autoStart !== undefined && typeof autoStart !== "boolean")
    throw new Error("instance.auto_start must be true or false, without quotes");
  return config;
}
function settings(config, defaultVersion) {
  if (defaultVersion && (config["factorio.version"] == null || config["factorio.version"] === "")) {
    config = {...config, "factorio.version": defaultVersion};
  }
  return Object.entries(config)
    .filter(([name, value]) => !NOT_APPLIED.has(name) && value !== null && value !== "")
    .map(([name, value]) => [name, typeof value === "object" ? JSON.stringify(value) : String(value)]);
}
module.exports = { parse, settings };
if (require.main === module) {
  const [mode, file] = process.argv.slice(2);
  try {
    // A save-only seed can also inherit the release track.
    const config = mode === "settings" && file === "" ? {} : parse(fs.readFileSync(file));
    if (mode === "auto-start") process.stdout.write(String(config["instance.auto_start"] ?? ""));
    else if (mode === "settings") process.stdout.write(settings(config, process.env.FACTORIO_VERSION).flat().map(text => text + "\0").join(""));
    else throw new Error("Usage: instance-config.cjs auto-start|settings FILE");
  } catch (error) { console.error(error.message); process.exitCode = 1; }
}
