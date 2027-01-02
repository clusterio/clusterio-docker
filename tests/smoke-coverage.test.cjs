const {test} = require("node:test");
const assert = require("node:assert/strict");
const {caseCoverage} = require("./smoke-coverage.cjs");

const cases = ["lifecycle", "upgrade"];
const lifecycle = {name: "lifecycle", status: "passed"};
const upgrade = {name: "upgrade", status: "passed"};

test("a passing single case leaves the rest of the suite uncovered", () => {
  assert.deepEqual(caseCoverage(cases, [lifecycle]), {complete: false, missing: ["upgrade"]});
  assert.deepEqual(caseCoverage(cases, []), {complete: false, missing: cases});
  assert.deepEqual(caseCoverage(cases, [lifecycle, lifecycle]), {complete: false, missing: ["upgrade"]});
});

test("coverage requires a passing result for every case", () => {
  for (const status of ["unverified", "running", "failed"]) {
    assert.deepEqual(caseCoverage(cases, [lifecycle, {...upgrade, status}]), {complete: false, missing: []});
  }
  assert.deepEqual(caseCoverage(cases, [upgrade, lifecycle]), {complete: true, missing: []});
});
