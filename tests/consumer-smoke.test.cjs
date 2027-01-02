const {test} = require("node:test");
const assert = require("node:assert/strict");
const {spawnSync} = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

function overrides(t, {fail, interrupt, logFailure="", terminalState=""}) {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "smoke-report-"));
  t.after(() => fs.rmSync(cwd, {recursive:true, force:true}));
  const result = spawnSync(process.execPath, [
    "--require", path.join(__dirname, "fixtures/smoke-docker.cjs"),
    path.join(__dirname, "consumer-smoke.mjs"), "controller", "host", "--skip-package", "--case", "overrides",
  ], {
    cwd, encoding:"utf8", timeout:10000,
    env:{...process.env, LOSE_OVERRIDE:fail ? "1" : "", INTERRUPT_CLEANUP:interrupt ? "1" : "",
      SMOKE_LOG_FAILURE:logFailure, SMOKE_TERMINAL_STATE:terminalState},
  });
  if (result.error) throw result.error;
  const root = path.join(cwd, "ci-artifacts");
  const [run] = fs.readdirSync(root);
  const read = file => fs.readFileSync(path.join(root, run, file), "utf8");
  return {result, run, read};
}

test("failed overrides preserve bounded, redacted logs under case-specific names before host removal", t => {
  const {result, run, read} = overrides(t, {fail:true, interrupt:true});
  assert.equal(result.status, 86, result.stderr);
  const host = read("overrides-" + run + "-host.log");
  assert.equal(host.length, 131072);
  assert.match(host, /tail 100\ndiagnostic \[REDACTED\]$/);
  assert.equal(read("overrides-" + run + "-controller.log"), "tail 100\ndiagnostic [REDACTED]");
});

for (const status of ["passed", "failed"]) {
  test("a " + status + " case is on disk even when final cleanup is interrupted", t => {
    const {result, read} = overrides(t, {fail:status === "failed", interrupt:true});
    assert.equal(result.status, 86, result.stderr);
    const report = JSON.parse(read("result.json"));
    assert.deepEqual(report.cases.map(c => [c.name, c.status]), [["overrides", status]]);
    assert.ok(Number.isFinite(Date.parse(report.cases[0].finishedAt)));
    assert.equal(report.cleanup, false);
    assert.equal(report.coverageComplete, false);
    assert.equal(report.verdict, undefined);
  });
}

test("final cleanup keeps the failed-case logs and records the failure verdict", t => {
  const {result, run, read} = overrides(t, {fail:true, interrupt:false});
  assert.equal(result.status, 1, result.stderr);
  const report = JSON.parse(read("result.json"));
  assert.equal(report.cleanup, true);
  assert.equal(report.verdict, "FAIL");
  assert.equal(report.cases[0].status, "failed");
  assert.equal(read("overrides-" + run + "-host.log"), read(run + "-host.log"));
});

for (const [logFailure, reason] of [
  ["error", "spawn failed [REDACTED]"],
  ["exit", "docker logs exited with status 23"],
  ["signal", "docker logs terminated by SIGTERM"],
  ["throw", "capture failed [REDACTED]"],
  ["ownership", "docker container failed (1): inspect denied [REDACTED]"],
]) {
  test("failed-case diagnostics retain the redacted reason for " + logFailure, t => {
    const {result, run, read} = overrides(t, {fail:true, logFailure});
    assert.equal(result.status, 1, result.stderr);
    const report = JSON.parse(read("result.json"));
    assert.deepEqual(report.incompleteDiagnostics, ["overrides-" + run + "-host: " + reason]);
    assert.equal(report.cases[0].status, "failed");
    assert.equal(report.cleanup, true);
    assert.doesNotMatch(read("result.json"), /eyJfixture/);
  });
}

for (const terminalState of ["exited", "dead"]) {
  test("health fails on the first " + terminalState + " state without retrying", t => {
    const {result, run, read} = overrides(t, {terminalState});
    assert.equal(result.status, 1, result.stderr);
    const report = JSON.parse(read("result.json"));
    assert.equal(report.cases[0].status, "failed");
    assert.ok(report.cases[0].error.includes(run + "-host " + terminalState + " before becoming healthy (exit code 17)"));
    assert.equal(report.cleanup, true);
  });
}

test("a failed isolated host with a healthy controller leaves the next cluster case runnable", async () => {
  const {createCaseRunner} = await import("./smoke-runner.mjs");
  const report = {cases: []};
  const ran = [];
  let writes = 0;
  const {clusterScenario} = createCaseRunner({
    report,
    isClusterHealthy: async () => true,
    writeReport: () => { writes++; },
  });
  await clusterScenario("rotation", async () => { ran.push("rotation"); throw new Error("host boom"); }, {isolatedHost: true});
  await clusterScenario("overrides", async () => { ran.push("overrides"); }, {isolatedHost: true});
  assert.deepEqual(ran, ["rotation", "overrides"]);
  assert.deepEqual(report.cases.map(c => [c.name, c.status]), [["rotation", "failed"], ["overrides", "passed"]]);
  assert.equal(writes, 2);
});

test("an isolated host failure when the controller died marks later cluster cases unverified", async () => {
  const {createCaseRunner} = await import("./smoke-runner.mjs");
  const report = {cases: []};
  const ran = [];
  const {clusterScenario} = createCaseRunner({
    report,
    isClusterHealthy: async () => false,
  });
  await clusterScenario("rotation", async () => { ran.push("rotation"); throw new Error("controller died"); }, {isolatedHost: true});
  await clusterScenario("overrides", async () => { ran.push("overrides"); }, {isolatedHost: true});
  assert.deepEqual(ran, ["rotation"]);
  assert.deepEqual(report.cases.map(c => [c.name, c.status, c.reason]), [
    ["rotation", "failed", undefined],
    ["overrides", "unverified", "Shared cluster failed in rotation"],
  ]);
});

test("a shared failure marks dependent cluster cases unverified while standalone cases still run", async () => {
  const {createCaseRunner} = await import("./smoke-runner.mjs");
  const report = {cases: []};
  const ran = [];
  const {scenario, clusterScenario} = createCaseRunner({report});
  await clusterScenario("lifecycle", async () => { ran.push("lifecycle"); throw new Error("cluster broken"); });
  await clusterScenario("shutdown", async () => { ran.push("shutdown"); });
  await scenario("first-setup", async () => { ran.push("first-setup"); });
  assert.deepEqual(ran, ["lifecycle", "first-setup"]);
  assert.deepEqual(report.cases.map(c => [c.name, c.status, c.reason]), [
    ["lifecycle", "failed", undefined],
    ["shutdown", "unverified", "Shared cluster failed in lifecycle"],
    ["first-setup", "passed", undefined],
  ]);
});

test("failed cluster setup marks subsequent isolated host cases unverified", async () => {
  const {createCaseRunner} = await import("./smoke-runner.mjs");
  const report = {cases: []};
  const ran = [];
  const {clusterScenario} = createCaseRunner({
    report,
    ensureCluster: async () => { throw new Error("controller failed to boot"); },
  });
  await clusterScenario("rotation", async () => { ran.push("rotation"); }, {isolatedHost: true});
  await clusterScenario("overrides", async () => { ran.push("overrides"); }, {isolatedHost: true});
  assert.deepEqual(ran, []);
  assert.deepEqual(report.cases.map(c => [c.name, c.status, c.reason]), [
    ["rotation", "failed", undefined],
    ["overrides", "unverified", "Shared cluster failed in rotation"],
  ]);
});
