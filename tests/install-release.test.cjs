const {test} = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const {packages} = require("../scripts/install-release.cjs");
const {overrides, mismatches, core, peerExcludes} = require("../scripts/clusterio-packages.cjs");
const all = ["global_chat", "player_sync", "player_auth", "research_sync", "statistics_exporter", "subspace_storage"];
test("default selection preserves all six bundled plugins", () => {
  for (const role of ["host", "controller"]) {
    const expected = [`@clusterio/${role}@2.1.1`, "@clusterio/ctl@2.1.1", "@clusterio/lib@2.1.1",
      ...all.map(name => `@clusterio/plugin-${name}@2.1.1`)].sort();
    assert.deepEqual(packages(role, "2.1.1").sort(), expected);
    assert.deepEqual(packages(role, "2.1.1", "all").sort(), expected);
  }
});
test("minimal and subset use pinned native packages", () => {
  assert.deepEqual(packages("host", "2.1.1", "none"), ["@clusterio/host@2.1.1","@clusterio/ctl@2.1.1","@clusterio/lib@2.1.1"]);
  assert.deepEqual(packages("controller", "2.1.1", "global_chat,statistics_exporter").sort(), [
    "@clusterio/controller@2.1.1", "@clusterio/ctl@2.1.1", "@clusterio/lib@2.1.1",
    "@clusterio/plugin-global_chat@2.1.1", "@clusterio/plugin-statistics_exporter@2.1.1",
  ]);
});
test("lib is pinned for every role and selection", () => {
  for (const role of ["host", "controller"]) for (const selection of ["all", "none", "player_sync"])
    assert.ok(packages(role, "2.1.1", selection).includes("@clusterio/lib@2.1.1"));
});
test("overrides hold every @clusterio package at the version, installed in this image or not", () => {
  const held = overrides("2.1.2");
  for (const name of ["controller", "ctl", "host", "lib", "web_ui", ...all.map(n => "plugin-" + n)])
    assert.equal(held["@clusterio/" + name], "2.1.2");
  assert.deepEqual(Object.keys(held).sort(), [...core].sort());
  assert.equal(core.length, 11);
  // npm rejects an override that differs from a direct dependency's spec: both must be the bare version.
  for (const spec of packages("controller", "2.1.2")) assert.equal(held[spec.slice(0, spec.lastIndexOf("@"))], "2.1.2");
});
test("invalid selections and roles fail before npm runs", () => {
  for (const selection of ["", "all,none", "global_chat,global_chat", "../x", "--ignore-scripts"])
    assert.throws(() => packages("host", "2.1.1", selection));
  assert.throws(() => packages("bad", "2.1.1"));
  assert.throws(() => packages("host", "latest"));
  assert.throws(() => packages("host", "2.1.1", "inventory_sync"), /CLUSTERIO_PLUGINS/);
});
test("release builds require Clusterio 2.1.1 or newer", () => {
  for (const version of ["1.9.9", "2.0.3", "2.1.0", "2.1.1-rc.1"])
    assert.throws(() => packages("host", version), /2\.1\.1/);
  for (const version of ["2.1.1", "2.1.2", "2.10.0", "3.0.0"])
    assert.ok(packages("host", version).includes("@clusterio/host@" + version));
});
test("mismatches reports every @clusterio package off the pinned version, nested included", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "install-release-"));
  const put = (dir, name, version) => {
    fs.mkdirSync(path.join(root, dir), {recursive: true});
    fs.writeFileSync(path.join(root, dir, "package.json"), JSON.stringify({name, version}));
  };
  try {
    put("node_modules/@clusterio/host", "@clusterio/host", "2.1.1");
    put("node_modules/@clusterio/lib", "@clusterio/lib", "2.1.1");
    put("node_modules/other", "other", "9.9.9");
    put("node_modules/@scope/other", "@scope/other", "9.9.9");
    assert.deepEqual(mismatches(path.join(root, "node_modules"), "2.1.1"), []);
    // The drift this guards against: a caret range resolving lib to a newer minor, hoisted or nested.
    put("node_modules/@clusterio/lib", "@clusterio/lib", "2.2.1");
    put("node_modules/@clusterio/host/node_modules/@clusterio/lib", "@clusterio/lib", "2.2.0");
    put("node_modules/other/node_modules/@clusterio/ctl", "@clusterio/ctl", "2.2.1");
    const wrong = mismatches(path.join(root, "node_modules"), "2.1.1").map(line => line.split(" ")[0]).sort();
    assert.deepEqual(wrong, ["@clusterio/ctl@2.2.1", "@clusterio/lib@2.2.0", "@clusterio/lib@2.2.1"]);
    assert.deepEqual(mismatches(path.join(root, "missing"), "2.1.1"), []);
  } finally { fs.rmSync(root, {recursive: true, force: true}); }
});
test("a peer range rules a version out unless it is unpublished workspace source", () => {
  const satisfies = (version, range) => range === version;
  assert.equal(peerExcludes("2.1.2", "2.1.2", satisfies), false);
  assert.equal(peerExcludes("2.2.0", "2.1.2", satisfies), true);
  assert.equal(peerExcludes("workspace:^", "2.1.2", satisfies), false);
});
