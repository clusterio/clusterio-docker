// Pure case-sequencing state machine shared by consumer-smoke.mjs and unit tests.

export function dependentCase(name, previous) {
  if (previous?.status === "failed" && (!previous.ready || !previous.isolatedHost)) {
    return {name, status: "unverified", reason: "Shared cluster failed in " + previous.name};
  }
}

export function createCaseRunner({
  selectedCase = "all",
  report,
  redact = value => String(value),
  onPass = () => {},
  onFail = () => {},
  ensureCluster = async () => {},
  isClusterHealthy = async () => true,
  writeReport = () => {},
}) {
  let previousClusterCase;

  async function scenario(name, fn) {
    if (selectedCase !== "all" && selectedCase !== name) return;
    const entry = {name, status: "running", startedAt: new Date().toISOString()};
    report.cases.push(entry);
    try {
      await fn();
      entry.status = "passed";
      onPass(name);
    } catch (error) {
      entry.status = "failed";
      entry.error = redact(error.stack ?? error.message ?? error);
      onFail(name, entry.error);
    } finally {
      entry.finishedAt = new Date().toISOString();
      writeReport();
    }
    return entry;
  }

  async function clusterScenario(name, fn, {isolatedHost = false} = {}) {
    if (selectedCase !== "all" && selectedCase !== name) return;
    const blocked = dependentCase(name, previousClusterCase);
    if (blocked) {
      report.cases.push(blocked);
      writeReport();
      return blocked;
    }
    let ready = false;
    const entry = await scenario(name, async () => {
      await ensureCluster();
      ready = true;
      await fn();
    });
    const healthy = ready && !(isolatedHost && entry.status === "failed" && !(await isClusterHealthy()));
    previousClusterCase = {name, status: entry.status, ready: healthy, isolatedHost};
    return entry;
  }

  return {scenario, clusterScenario};
}
