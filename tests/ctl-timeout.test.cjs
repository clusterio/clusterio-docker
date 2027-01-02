// Static contract for literal shell invocations. This cannot resolve variables or
// prove deadlines at runtime. seed-instances-order.test.sh exercises hung commands.
const {test} = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

test("direct controller calls in image scripts set a timeout and a kill grace period", () => {
  const scripts = path.join(__dirname, "../scripts");
  const callers = new Set();
  for (const name of fs.readdirSync(scripts).filter(file => file.endsWith(".sh"))) {
    const source = fs.readFileSync(path.join(scripts, name), "utf8").replace(/\\\r?\n/g, " ");
    for (const line of source.split(/\r?\n/)) {
      if (line.trimStart().startsWith("#")) continue;
      for (const call of line.matchAll(/(?:\bnpx\s+(?:-\S+\s+)*|\S*\/\.bin\/)clusterioctl\b/g)) {
        // Editing the local control config never opens a connection.
        const args = line.slice(call.index + call[0].length);
        if (/^\s+--log-level error config set ctl\.\S+\s/.test(args)) continue;
        callers.add(name);
        assert.match(line.slice(0, call.index),
          /\btimeout\s+-k\s+[1-9]\d*\s+(?:[1-9]\d*|"\$\w+")\s+gosu\s+clusterio\s+$/,
          name + ": " + line.trim());
      }
    }
  }
  // A missed command form must not leave a controller-facing script unchecked.
  for (const name of ["default-mod-pack", "export-host-lib", "host-entrypoint",
    "regenerate-export-data", "seed-instances", "seed-mods"]) {
    assert.ok(callers.has(name + ".sh"), "No direct controller call found in " + name + ".sh");
  }
});
