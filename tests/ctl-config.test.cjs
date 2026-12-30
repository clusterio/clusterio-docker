const { test } = require("node:test");
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

test("derive changes only the host's copy and requires the current ctl token key", t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ctl-config-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const shared = path.join(dir, "shared.json"), copy = path.join(dir, "host.json");
  const url = "http://controller:8080/";
  const derive = () => spawnSync(process.execPath, [
    path.join(__dirname, "../scripts/ctl-config.cjs"), "derive", shared, copy, url,
  ]);
  const old = JSON.stringify({ "control.controller_token": "fixture" });
  fs.writeFileSync(shared, old);
  assert.equal(derive().status, 1);
  assert.equal(fs.existsSync(copy), false);
  assert.equal(fs.readFileSync(shared, "utf8"), old);

  const config = { "ctl.controller_token": "fixture", "ctl.controller_url": "http://localhost:8080/" };
  fs.writeFileSync(shared, JSON.stringify(config));
  assert.equal(derive().status, 0);
  assert.equal(fs.readFileSync(shared, "utf8"), JSON.stringify(config));
  assert.deepEqual(JSON.parse(fs.readFileSync(copy, "utf8")), { ...config, "ctl.controller_url": url });
  if (process.platform !== "win32") assert.equal(fs.statSync(copy).mode & 0o777, 0o600);
});
