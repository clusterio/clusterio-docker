#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/mods"
export CALL_LOG="$WORK/calls.jsonl"
cat > "$WORK/bin/gosu" <<'SH'
#!/bin/bash
shift
exec "$@"
SH
cat > "$WORK/bin/npx" <<'SH'
#!/bin/bash
node - "$@" <<'JS'
const args = process.argv.slice(2);
// STUB_BRIEF: the first call with an argument that ends in it fails, later ones work.
const fs = require("node:fs"), brief = process.env.STUB_BRIEF;
if (brief && args.some(arg => arg.endsWith(brief)) && !fs.readFileSync(process.env.CALL_LOG, "utf8").includes(brief)) {
  process.env.STUB_FAIL = brief; process.env.STUB_ERR = "Session Closed";
}
require("node:fs").appendFileSync(process.env.CALL_LOG, JSON.stringify(args) + "\n");
// STUB_FAIL: a call with an argument that ends in one of these fails like clusterioctl does.
if ((process.env.STUB_FAIL || "").split(" ").filter(Boolean).some(end => args.some(arg => arg.endsWith(end)))) {
  console.error("[error] Error running command: " + process.env.STUB_ERR);
  process.exit(1);
}
JS
SH
# The pause between two tries need not be real; it is recorded.
printf '#!/bin/bash\necho "$1" >> "$SLEEPS"\n' > "$WORK/bin/sleep"
export SLEEPS="$WORK/sleeps"
chmod +x "$WORK/bin/gosu" "$WORK/bin/npx" "$WORK/bin/sleep"
export PATH="$WORK/bin:$PATH"
sed "s|SEED_MODS_DIR=\"/clusterio/seed-data/mods\"|SEED_MODS_DIR=\"$WORK/mods\"|" \
  "$REPO_ROOT/scripts/seed-mods.sh" > "$WORK/seeder.sh"

for zip in ore_tools_1.9.0 ore_tools_1.10.0 patch_0.1.9 patch_0.1.10 major_9.0.0 major_10.0.0 \
  Same_1.0.0 same_2.0.0 only_1.2.3 forward_1.2.0 forward_1.3.0; do
  touch "$WORK/mods/$zip.zip"
done

for attempt in 1 2; do
  : > "$CALL_LOG"
  bash "$WORK/seeder.sh" "$WORK/control.json" 42
  node - <<'JS'
const assert = require("node:assert/strict");
const calls = require("node:fs").readFileSync(process.env.CALL_LOG, "utf8").trim().split("\n").map(JSON.parse);
assert.equal(calls.filter(args => args.includes("upload")).length, 11);
const edits = calls.filter(args => args.includes("edit"));
assert.equal(edits.length, 1);
const args = edits[0];
assert.deepEqual(args.slice(args.indexOf("--add-mods") + 1, args.indexOf("--config")).sort(),
  ["Same:1.0.0", "forward:1.3.0", "major:10.0.0", "only:1.2.3", "ore_tools:1.10.0", "patch:0.1.10", "same:2.0.0"]);
JS
  echo "PASS numeric major/minor/patch selection, exact names, upload retention, run $attempt"
done

: > "$CALL_LOG"
bash "$WORK/seeder.sh" "$WORK/control.json" "" > "$WORK/out" 2>&1
node - <<'JS'
const assert = require("node:assert/strict");
const calls = require("node:fs").readFileSync(process.env.CALL_LOG, "utf8").trim().split("\n").map(JSON.parse);
assert.equal(calls.filter(args => args.includes("upload")).length, 11);
assert.equal(calls.filter(args => args.includes("edit")).length, 0);
JS
grep -qF "WARNING: uploaded, but added to no mod pack" "$WORK/out"
echo "PASS without a default mod pack the mods are uploaded, and the log says that no pack got them"

# One zip of `forward` and the only one of `only` are refused. An instance needs every mod of
# its pack, so neither goes in; the older `forward` that did arrive does not take its place.
: > "$CALL_LOG"
STUB_FAIL="forward_1.3.0.zip only_1.2.3.zip" STUB_ERR="Unable to find info.json" \
  bash "$WORK/seeder.sh" "$WORK/control.json" 42 > "$WORK/out" 2>&1 && { echo "FAIL: refused mods, but exit 0"; exit 1; }
node - <<'JS'
const assert = require("node:assert/strict");
const calls = require("node:fs").readFileSync(process.env.CALL_LOG, "utf8").trim().split("\n").map(JSON.parse);
const uploads = calls.filter(args => args.includes("upload"));
assert.equal(new Set(uploads.map(args => args.find(arg => arg.endsWith(".zip")))).size, 11, "a refused upload stopped the others");
assert.equal(uploads.length, 11 + 2 * 2, "each refused upload is tried three times, the others once");
const args = calls.find(args => args.includes("edit"));
assert.deepEqual(args.slice(args.indexOf("--add-mods") + 1, args.indexOf("--config")).sort(),
  ["Same:1.0.0", "major:10.0.0", "ore_tools:1.10.0", "patch:0.1.10", "same:2.0.0"]);
JS
grep -qF "ERROR: could not upload forward_1.3.0.zip: [error] Error running command: Unable to find info.json" "$WORK/out"
grep -qF "2 file(s) were not uploaded" "$WORK/out"
if grep -qF "Mod seeding complete." "$WORK/out"; then echo "FAIL: seeding with refused mods is called complete"; exit 1; fi
echo "PASS a mod whose upload failed stays out of the mod pack, the others go in, and the log has the reason"

: > "$CALL_LOG"
STUB_FAIL="--add-mods" STUB_ERR="Permission denied" bash "$WORK/seeder.sh" "$WORK/control.json" 42 > "$WORK/out" 2>&1 \
  && { echo "FAIL: the mod pack was not changed, but exit 0"; exit 1; }
grep -qF "ERROR: could not add mods to mod pack 42: [error] Error running command: Permission denied" "$WORK/out"
if grep -qF "Mods added" "$WORK/out"; then echo "FAIL: a refused change is reported as made"; exit 1; fi
echo "PASS a mod pack that can't be changed is reported with the reason"

: > "$CALL_LOG"; : > "$SLEEPS"
STUB_BRIEF=only_1.2.3.zip bash "$WORK/seeder.sh" "$WORK/control.json" 42 > "$WORK/out" 2>&1
grep -qF "Upload failed ([error] Error running command: Session Closed), trying again in 5s..." "$WORK/out"
grep -qF "only:1.2.3" "$CALL_LOG"
[ "$(cat "$SLEEPS")" = 5 ]
echo "PASS an upload that fails briefly is tried again and its mod goes into the pack"

touch "$WORK/mods/no-version.zip"
STUB_FAIL="no-version.zip" STUB_ERR="Unable to find info.json" bash "$WORK/seeder.sh" "$WORK/control.json" 42 > "$WORK/out" 2>&1 \
  && { echo "FAIL: a refused file without a version in its name, but exit 0"; exit 1; }
grep -qF "ERROR: could not upload no-version.zip" "$WORK/out"
echo "PASS a refused file without a version in its name counts too"
rm "$WORK/mods/no-version.zip"

touch "$WORK/mods/big_1.0.0 (1).zip"
bash "$WORK/seeder.sh" "$WORK/control.json" 42 > "$WORK/out" 2>&1 && { echo "FAIL: a mod that is in no pack, but exit 0"; exit 1; }
grep -qF "ERROR: big_1.0.0 (1).zip is not named like name_1.2.3.zip" "$WORK/out"
rm "$WORK/mods/big_1.0.0 (1).zip"
echo "PASS a mod that a browser renamed is reported, because instances would run without it"

# A controller that never answers: three tries for the first mod, one for each other.
cat > "$WORK/bin/timeout" <<'SH'
#!/bin/bash
echo "$*" >> "$CALL_LOG"
exit 124
SH
chmod +x "$WORK/bin/timeout"
: > "$CALL_LOG"
bash "$WORK/seeder.sh" "$WORK/control.json" 42 > "$WORK/out" 2>&1 && { echo "FAIL: no answer, but exit 0"; exit 1; }
[ "$(grep -c "mod upload" "$CALL_LOG")" -eq 13 ]
echo "PASS without any answer only the first mod is tried again"
