// The verdict concerns the requested run. Coverage always concerns the whole suite.
function caseCoverage(cases, results) {
  const reported = new Set(results.map(entry => entry.name));
  const missing = cases.filter(name => !reported.has(name));
  const complete = missing.length === 0 && results.every(entry => entry.status === "passed");
  return {complete, missing};
}

module.exports = {caseCoverage};
