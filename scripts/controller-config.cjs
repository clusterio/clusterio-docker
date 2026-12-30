// Reads seeded controller & plugin config files for seed-controller-config.sh.
//
// Reads (when present, in deterministic order):
//   1. <dir>/config.json
//   2. <dir>/plugins/*.json (sorted lexicographically; *.example.json skipped)
//
// Supports ${ENV_VAR} expansion inside string values (including nested objects/arrays)
// so test tokens/secrets stay in .env instead of committed JSON files. Use $$ for a
// literal $. Fails loudly if a referenced environment variable is unset or empty.
//
// CLI usage:
//   node scripts/controller-config.cjs settings <seed-controller-dir>
// Prints NAME NUL VALUE NUL pairs (safe for spaces, newlines, and JSON objects).
"use strict";
const fs = require("node:fs");
const path = require("node:path");

// Container-managed fields that must not be overwritten by a seed file.
const NOT_APPLIED = new Set([
  "controller.auth_secret",
  "controller.database_directory",
  "controller.http_port",
  "_warning",
  "_comment",
]);

function parse(buffer) {
  // Windows PowerShell 5.1 writes UTF-16 when a command's output is redirected to a file.
  const text = buffer[0] === 0xff && buffer[1] === 0xfe ? buffer.toString("utf16le") : buffer.toString("utf8");
  const config = JSON.parse(text.replace(/^\uFEFF/, ""));
  if (config === null || typeof config !== "object" || Array.isArray(config)) {
    throw new Error("expected a JSON object of Clusterio config fields, such as {\"asset_library.run_library\": true}");
  }
  return config;
}

function expandString(text, env, fieldName) {
  return text.replace(/\$\$|\$\{([A-Za-z_][A-Za-z0-9_]*)\}/g, (match, varName) => {
    if (match === "$$") return "$";
    const value = env[varName];
    if (value === undefined || value === "") {
      throw new Error(`field '${fieldName}' references \${${varName}}, which is unset or empty`);
    }
    return value;
  });
}

function expandValue(value, env, fieldName) {
  if (typeof value === "string") return expandString(value, env, fieldName);
  if (Array.isArray(value)) return value.map(item => expandValue(item, env, fieldName));
  if (value !== null && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[k] = expandValue(v, env, fieldName);
    }
    return out;
  }
  return value;
}

function discoverSeedFiles(seedDir) {
  if (!seedDir || !fs.existsSync(seedDir)) return [];
  const files = [];
  const mainConfig = path.join(seedDir, "config.json");
  if (fs.existsSync(mainConfig) && fs.statSync(mainConfig).isFile()) {
    files.push(mainConfig);
  }
  const pluginsDir = path.join(seedDir, "plugins");
  if (fs.existsSync(pluginsDir) && fs.statSync(pluginsDir).isDirectory()) {
    const entries = fs.readdirSync(pluginsDir)
      .filter(name => name.endsWith(".json") && !name.endsWith(".example.json"))
      .sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    for (const name of entries) {
      const full = path.join(pluginsDir, name);
      if (fs.statSync(full).isFile()) files.push(full);
    }
  }
  return files;
}

function collectSettings(seedDir, env = process.env) {
  const merged = new Map();
  for (const file of discoverSeedFiles(seedDir)) {
    let config;
    try {
      config = parse(fs.readFileSync(file));
    } catch (err) {
      throw new Error(`Failed to parse ${path.basename(file)}: ${err.message}`);
    }
    for (const [name, rawValue] of Object.entries(config)) {
      if (NOT_APPLIED.has(name) || rawValue === undefined) continue;
      if (!/^[a-zA-Z0-9_-]+\.[a-zA-Z0-9_.-]+$/.test(name)) {
        throw new Error(`Invalid Clusterio config field '${name}' in ${path.basename(file)} (expected '<group>.<field>')`);
      }
      const value = expandValue(rawValue, env, name);
      // Clusterio coerces "" to null for optional fields when passed via `config set`.
      const serialized = value === null ? "" : (typeof value === "object" ? JSON.stringify(value) : String(value));
      merged.set(name, serialized);
    }
  }
  return [...merged.entries()];
}

module.exports = { parse, expandValue, discoverSeedFiles, collectSettings, NOT_APPLIED };

if (require.main === module) {
  const [mode, dir] = process.argv.slice(2);
  try {
    if (mode !== "settings" || !dir) {
      throw new Error("Usage: controller-config.cjs settings SEED_CONTROLLER_DIR");
    }
    const entries = collectSettings(dir, process.env);
    process.stdout.write(entries.flat().map(text => text + "\0").join(""));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
