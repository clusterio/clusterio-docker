const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const { requireSupportedVersion, roles, bundled: all, overrides, mismatches } = require("./clusterio-packages.cjs");
// Pin lib alongside the role and ctl so a caret dependency cannot pull a newer
// minor. --save-exact keeps the direct specs consistent with npm overrides when
// plugins are installed later. install-npm-plugins.cjs checks their peer ranges.
function packages(role, version, selection = "all") {
  if (!roles.includes(role)) throw new Error("Invalid Clusterio role");
  requireSupportedVersion(version);
  const names = selection === "all" ? all : selection === "none" ? [] : selection.split(",");
  if (new Set(names).size !== names.length || names.some(n => !all.includes(n)))
    throw new Error("CLUSTERIO_PLUGINS must be all, none, or unique comma-separated bundled plugin names");
  return [role, "ctl", "lib", ...names.map(n => "plugin-" + n)].map(n => "@clusterio/" + n + "@" + version);
}
module.exports = { packages };
if (require.main === module) {
  const [, version] = process.argv.slice(2);
  const specs = packages(...process.argv.slice(2));
  // Written before the install so the lock file is resolved under the overrides from the start.
  const rootManifest = path.join(process.cwd(), "package.json");
  const root = fs.existsSync(rootManifest) ? JSON.parse(fs.readFileSync(rootManifest, "utf8")) : {};
  fs.writeFileSync(rootManifest, JSON.stringify({ ...root, overrides: { ...root.overrides, ...overrides(version) } }, null, 2) + "\n");
  execFileSync("npm", ["install", "--omit=dev", "--no-audit", "--no-fund", "--save-exact", ...specs],
    { stdio: "inherit" });
  const wrong = mismatches(path.join(process.cwd(), "node_modules"), version);
  if (wrong.length) {
    console.error("Release install is not uniformly Clusterio " + version + ":\n  " + wrong.join("\n  "));
    process.exit(1);
  }
}
