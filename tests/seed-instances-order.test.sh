#!/bin/bash
# seed-instances-order.test.sh
#
# Asserts seed-instances.sh pushes no instance config after `instance assign`, except
# instance.auto_start once every save has arrived; applies every setting of a valid
# instance.json however it is written; continues with an instance that an earlier run left
# unfinished;
# addresses each seed folder's host by the id its token names (falling back to the
# host's name only when unique), gives up at once on a start the controller refuses for
# missing plugin mods, creates no instance for a host that is not connected (exit 75 when
# that is the only failure) and seeds it on a later run, skips an existing instance that
# has a host, reports one without a host as a failure, and creates nothing from an
# instance or host list it cannot read.
# `npx` and `gosu` are shimmed onto PATH and every clusterioctl call is recorded.
#
# requires: bash, node (seed-instances.sh parses instance.json and clusterioctl's JSON
#           with it), coreutils
# produces: exit 0 when the ordering holds, exit 1 with the call log dumped
# does not: run Docker, a cluster, or any real clusterioctl — it checks which calls
#           the script issues and in what order, not what Clusterio does with them.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SEED_SCRIPT="$REPO_ROOT/scripts/seed-instances.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILURES=0
fail() { echo "FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }
pass() { echo "PASS: $*"; }

# The order checker. Separate from the run so cases 2 and 3 can drive it directly.
#
# `|| true`: "no such call" is an answer here, not an error — without it a
# non-matching grep aborts the test under `set -e` + pipefail.
first_line() { grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1 || true; }
last_line()  { grep -nF -- "$2" "$1" 2>/dev/null | tail -1 | cut -d: -f1 || true; }
# The last config push that is not instance.auto_start, which has a rule of its own.
last_config() { grep -nF -- "instance config set $2" "$1" 2>/dev/null | grep -vF " instance.auto_start " | tail -1 | cut -d: -f1 || true; }

# check_order <log> <instance-name> <expect-config: yes|no>
# Echoes the reasons it rejected the log; returns 0 only if every rule holds.
check_order() {
  local log="$1" name="$2" expect_config="$3"
  local create assign upload start last_config auto rc=0

  create=$(first_line "$log" "instance create $name")
  assign=$(first_line "$log" "instance assign $name")
  upload=$(first_line "$log" "instance save upload $name")
  start=$(first_line "$log" "instance start $name")
  last_config=$(last_config "$log" "$name")
  auto=$(first_line "$log" "instance config set $name instance.auto_start ")

  # Presence first: an empty or mis-shimmed log has nothing to compare, so every
  # ordering rule below would hold vacuously.
  for req in create:"$create" assign:"$assign" upload:"$upload" start:"$start"; do
    if [ -z "${req#*:}" ]; then
      echo "  no '${req%%:*}' call recorded for $name"
      rc=1
    fi
  done
  if [ "$expect_config" = "yes" ] && [ -z "$last_config" ]; then
    echo "  no 'instance config set' recorded for $name (instance.json was not applied)"
    rc=1
  fi
  [ "$rc" -eq 0 ] || return 1

  # The property: every config push precedes the assign.
  if [ -n "$last_config" ] && [ "$last_config" -gt "$assign" ]; then
    echo "  config set for $name at line $last_config is AFTER assign at line $assign"
    rc=1
  fi
  # upload and start both need an assigned host, so they stay after assign.
  # A host that restarts starts every instance with auto_start, so it is set after the saves.
  if [ -n "$auto" ] && { [ "$auto" -lt "$(last_line "$log" "instance save upload $name")" ] || [ "$auto" -gt "$start" ]; }; then
    echo "  instance.auto_start for $name at line $auto is not between the last save upload and start ($start)"
    rc=1
  fi
  [ "$create" -lt "$assign" ] || { echo "  create ($create) is not before assign ($assign)"; rc=1; }
  [ "$upload" -gt "$assign" ] || { echo "  save upload ($upload) is not after assign ($assign)"; rc=1; }
  [ "$start" -gt "$upload" ]  || { echo "  start ($start) is not after save upload ($upload)"; rc=1; }
  return "$rc"
}

# ---------------------------------------------------------------------------
# Case 1 — a real run of scripts/seed-instances.sh against shimmed tooling
# ---------------------------------------------------------------------------
echo "=== Case 1: real seed-instances.sh run, clusterioctl shimmed ==="

CALL_LOG="$WORK/calls.log"
: > "$CALL_LOG"

mkdir -p "$WORK/bin"

# gosu runs a command as another user; here it just drops the user argument.
cat > "$WORK/bin/gosu" <<'SH'
#!/bin/bash
shift
exec "$@"
SH

# clusterioctl stand-in. Records every invocation and answers the lookups in
# clusterioctl 2.1's `--output json` shapes, so the script's own parsing is
# exercised as written. Without `--output json` a list gets a table, which that
# parsing rejects. Commands with no result print what clusterioctl prints for them.
#   STUB_HOSTS       `host list` answer (JSON array)
#   STUB_HOSTS_FAIL  when set, `host list` fails the way clusterioctl does in JSON mode
#   STUB_OFFLINE     host ids (space separated) `host list` reports as not connected
#   STUB_HOSTS_LATE  `fail` or `garbage`: a `host list` issued after the first `instance
#                    list` fails, or exits 0 with output that is not JSON
#   STUB_START_ERR   when set, `instance start` prints it on stderr and exits 1
#   STUB_ASSIGN_ERR  when set, `instance assign` prints it on stderr and exits 1
#   STUB_REFUSE      a setting that `instance config set` refuses, with STUB_REFUSE_ERR
#   STUB_UPLOAD_ERR  when set, `instance save upload` prints it on stderr and exits 1, for
#                    every save or only for the one named STUB_UPLOAD_ONLY
#   STUB_SAVES       NAME or NAME=SIZE of saves `instance save list` reports beside the uploaded
#                    ones. The seed saves here are empty, so 0 is the size of one that arrived
#   STUB_SAVES_FAIL  when set, `instance save list` fails
#   STUB_EXPORT_FAIL when set, `instance export-data` exits 1, with STUB_EXPORT_ERR on stderr if set
#   STUB_HOST_CONFIG_FAIL  when set, `host config list` fails
#   STUB_HANG        when set, a call whose arguments contain it never answers
#   STUB_INSTANCES_FAIL  when set, `instance list` fails
#   STUB_EXTRA_INSTANCE  when set, a JSON object `instance list` reports as one more
#                    instance, which nothing created (an instance in a given state)
#   STUB_INSTANCES_GARBAGE  when set, `instance list` exits 0 with output that is not JSON
# An assign that succeeds is noted in $CALL_LOG.assigned and a start that succeeds in
# $CALL_LOG.started. `instance list` reports that host as the instance's assignedHost and the
# start as a non-zero startedAtMs. For an instance never assigned it answers as clusterioctl
# 2.1.2 does: status "unassigned", no assignedHost, gamePort or factorioVersion.
cat > "$WORK/bin/npx" <<'SH'
#!/bin/bash
if [ "${1:-}" != "clusterioctl" ]; then
  exec command npx "$@"
fi
shift
printf '%s\n' "$*" >> "$CALL_LOG"

json=false
case " $* " in *" --output json "*) json=true ;; esac
args="$*"
# A controller that accepts the connection and never answers: only a signal ends this.
if [ -n "${STUB_HANG:-}" ]; then
  case "$args" in *"$STUB_HANG"*) exec tail -f /dev/null ;; esac
fi
if [ -n "${STUB_INSTANCES_FAIL:-}" ]; then
  case "$args" in *"instance list"*) echo '{"error":"CommandError","message":"Session timed out"}'; exit 1 ;; esac
fi
case "$args" in
  *"instance list"*|*"host list"*|*"host config list"*)
    if [ "$json" != "true" ]; then
      echo "name         | id    | assignedHost | gamePort | status"
      exit 0
    fi
    ;;
esac
case "$args" in
  *"host list"*)
    late=""
    grep -qF "instance list" "$CALL_LOG" && late="${STUB_HOSTS_LATE:-}"
    if [ -n "${STUB_HOSTS_FAIL:-}" ] || [ "$late" = fail ]; then
      echo '{"error":"CommandError","message":"Session timed out"}'
      exit 1
    fi
    if [ "$late" = garbage ]; then
      echo "Loaded 6 plugins from plugin-list.json"
      exit 0
    fi
    node -e '
      const offline = process.argv[1].split(" ");
      const hosts = JSON.parse(process.argv[2]);
      console.log(JSON.stringify(hosts.map(h => offline.includes(String(h.id)) ? { ...h, connected: false } : h)));
    ' "${STUB_OFFLINE:-}" "${STUB_HOSTS:-[]}"
    ;;
  *"host config list"*)
    if [ -n "${STUB_HOST_CONFIG_FAIL:-}" ]; then echo '{"error":"CommandError","message":"Session timed out"}'; exit 1; fi
    printf '{"host.name":"clusterio-host-1","host.factorio_directory":"/opt/factorio"}\n'
    ;;
  *"instance list"*)
    if [ -n "${STUB_INSTANCES_GARBAGE:-}" ]; then
      echo "Loaded 6 plugins from plugin-list.json"
      exit 0
    fi
    sep="" out="["
    if [ -n "${STUB_EXTRA_INSTANCE:-}" ]; then
      out+="$STUB_EXTRA_INSTANCE"
      sep=","
    fi
    while IFS= read -r line; do
      case "$line" in
        *"instance create "*)
          n="${line##*instance create }"; n="${n%% *}"
          started=0
          grep -qxF "$n" "$CALL_LOG.started" 2>/dev/null && started=1764300000000
          host=$(awk -v n="$n" '$1 == n { h = $2 } END { print h }' "$CALL_LOG.assigned" 2>/dev/null || true)
          if [ -z "$host" ]; then
            out+="$sep{\"name\":\"$n\",\"id\":254111007,\"status\":\"unassigned\",\"startedAtMs\":$started,\"updatedAtMs\":0,\"excludeFromStartAll\":false,\"isTemplate\":false}"
          else
            status=stopped
            [ "$started" != 0 ] && status=running
            out+="$sep{\"name\":\"$n\",\"id\":254111007,\"assignedHost\":$host,\"status\":\"$status\",\"factorioVersion\":\"latest\",\"startedAtMs\":$started}"
          fi
          sep=","
          ;;
      esac
    done < "$CALL_LOG"
    printf '%s]\n' "$out"
    ;;
  *"instance export-data "*)
    if [ -n "${STUB_EXPORT_FAIL:-}" ]; then
      [ -z "${STUB_EXPORT_ERR:-}" ] || printf '%s\n' "$STUB_EXPORT_ERR" >&2
      exit 1
    fi
    echo "Command ran successfully"
    ;;
  *"instance config set "*)
    if [ -n "${STUB_REFUSE:-}" ] && [[ "$args" == *" $STUB_REFUSE "* ]]; then
      printf '%s\n' "$STUB_REFUSE_ERR" >&2
      exit 1
    fi
    echo "Command ran successfully"
    ;;
  *"instance save upload "*)
    if [ -n "${STUB_UPLOAD_ERR:-}" ] && [[ "$args" == *"/${STUB_UPLOAD_ONLY:-}"* ]]; then
      printf '%s\n' "$STUB_UPLOAD_ERR" >&2
      exit 1
    fi
    file="${args##*instance save upload }"; file="${file%% --config*}"; file="${file#* }"
    echo "$(basename "$file") $(stat -c %s "$file")" >> "$CALL_LOG.saves"
    ;;
  *"instance save list "*)
    if [ -n "${STUB_SAVES_FAIL:-}" ]; then echo '{"error":"CommandError","message":"Session timed out"}'; exit 1; fi
    { cat "$CALL_LOG.saves" 2>/dev/null || true; printf '%s\n' ${STUB_SAVES:-}; } | sed '/^$/d' \
      | node -e 'const n=require("fs").readFileSync(0,"utf8").split("\n").filter(Boolean);console.log(JSON.stringify(n.map(line=>{const [name,size]=line.split(/[ =]/);return {instanceId:254111007,type:"file",name,size:Number(size??0)};})))'
    ;;
  *"instance assign "*)
    if [ -n "${STUB_ASSIGN_ERR:-}" ]; then
      printf '%s\n' "$STUB_ASSIGN_ERR" >&2
      exit 1
    fi
    assigned="${args##*instance assign }"
    printf '%s\n' "$assigned" | cut -d' ' -f1,2 >> "$CALL_LOG.assigned"
    if [ "$json" = "true" ]; then echo '{"success":true}'; else echo "Command ran successfully"; fi
    ;;
  *"instance start"*)
    if [ -n "${STUB_START_ERR:-}" ]; then
      printf '%s\n' "$STUB_START_ERR" >&2
      exit 1
    fi
    started="${args##*instance start }"
    printf '%s\n' "${started%% *}" >> "$CALL_LOG.started"
    if [ "$json" = "true" ]; then echo '{"success":true}'; else echo "Command ran successfully"; fi
    ;;
  *)
    if [ "$json" = "true" ]; then echo '{"success":true}'; else echo "Command ran successfully"; fi
    ;;
esac
exit 0
SH

# The pauses between two looks at a stand-in need not be real. Time limits still are.
SLEEP=$(command -v sleep)
printf '#!/bin/bash\nexec %s 0.1\n' "$SLEEP" > "$WORK/bin/sleep"
chmod +x "$WORK/bin/gosu" "$WORK/bin/npx" "$WORK/bin/sleep"

# A host token as provision-hosts.cjs writes it: only the payload's `host` claim matters here.
fake_token() {
  node -e 'console.log("x." + Buffer.from(JSON.stringify({aud: "host", host: Number(process.argv[1])})).toString("base64url") + ".y")' "$1"
}

# run_seed <dir> <host-count> <env assignments...>
# Runs seed-instances.sh on the fixture tree <dir>/seed-data with tokens from
# <dir>/tokens. Leaves the output in <dir>/run.out, the calls in <dir>/calls.log
# and the exit status in $run_rc.
run_seed() {
  : > "$1/calls.log"
  rm -rf "$1/calls.log.assigned" "$1/calls.log.started" "$1/calls.log.saves" "$1/state"
  run_seed_again "$@"
}

# run_seed_again <dir> <host-count> <env assignments...>
# The same, against the cluster the earlier runs on <dir> left behind.
run_seed_again() {
  local dir="$1" count="$2"; shift 2
  mkdir -p "$dir/tokens"
  set +e
  # The outer limit turns a script that waits forever (a call that lost its own limit)
  # into a failed case instead of a test that never returns.
  timeout -k 5 300 env PATH="$WORK/bin:$PATH" CALL_LOG="$dir/calls.log" SEED_DATA_DIR="$dir/seed-data" \
    TOKENS_DIR="$dir/tokens" SEED_STATE_DIR="$dir/state" "$@" bash "$SEED_SCRIPT" "$WORK/config-control.json" "$count" > "$dir/run.out" 2>&1
  run_rc=$?
  set -e
}

# AutoInstance's instance.json has several fields, so the ordering has something to violate.
# NoConfigInstance has none but instance.auto_start, and it stays stopped.
mkdir -p "$WORK/seed-data/hosts/clusterio-host-1/AutoInstance"
mkdir -p "$WORK/seed-data/hosts/clusterio-host-1/NoConfigInstance"
cat > "$WORK/seed-data/hosts/clusterio-host-1/AutoInstance/instance.json" <<'JSON'
{
	"instance.id": 1234,
	"instance.name": "AutoInstance",
	"instance.assigned_host": 9,
	"instance.auto_start": true,
	"factorio.settings": { "auto_pause": false, "name": "seed order fixture" },
	"factorio.enable_whitelist": false
}
JSON
echo '{"instance.auto_start": false}' > "$WORK/seed-data/hosts/clusterio-host-1/NoConfigInstance/instance.json"
: > "$WORK/seed-data/hosts/clusterio-host-1/AutoInstance/world.zip"
: > "$WORK/seed-data/hosts/clusterio-host-1/NoConfigInstance/world.zip"

echo '{}' > "$WORK/config-control.json"

# No token file. A unique registered host name resolves the seed folder.
UPGRADED_HOSTS='[{"version":"2.1.1","name":"clusterio-host-1","id":1,"connected":true,"tokenValidAfter":0,"isDeleted":false}]'

run_log="$WORK/run.out"
run_seed "$WORK" 0 STUB_HOSTS="$UPGRADED_HOSTS"

if [ "$run_rc" -ne 0 ]; then
  fail "seed-instances.sh exited $run_rc under the stubs"
  sed 's/^/    /' "$run_log" >&2
else
  pass "seed-instances.sh completed under the stubs"
fi

echo "--- recorded clusterioctl calls ---"
sed 's/^/    /' "$CALL_LOG"
echo "-----------------------------------"

if reasons=$(check_order "$CALL_LOG" AutoInstance yes); then
  pass "AutoInstance: every config push precedes assign; upload and start follow it"
else
  fail "AutoInstance ordering violated"
  printf '%s\n' "$reasons" >&2
fi

if grep -qF "instance start NoConfigInstance" "$CALL_LOG"; then
  fail "NoConfigInstance was started despite instance.auto_start=false"
else
  pass "NoConfigInstance was not started (auto_start=false honoured)"
fi

assign_line=$(first_line "$CALL_LOG" "instance assign NoConfigInstance")
late_config=$(last_config "$CALL_LOG" NoConfigInstance)
if [ -z "$assign_line" ]; then
  fail "NoConfigInstance was never assigned — harness did not exercise it"
elif [ -n "$late_config" ] && [ "$late_config" -gt "$assign_line" ]; then
  fail "NoConfigInstance config set at line $late_config is after assign at line $assign_line"
else
  pass "NoConfigInstance: no config push after assign"
fi

# Catch-all over every instance in the fixture, including ones added later or a
# refactor that batches all assigns ahead of configuration.
last_assign=$(last_line "$CALL_LOG" "instance assign ")
last_any_config=$(last_config "$CALL_LOG" "")
if [ -n "$last_any_config" ] && [ -n "$last_assign" ] && [ "$last_any_config" -gt "$last_assign" ]; then
  fail "some 'instance config set' (line $last_any_config) runs after the last assign (line $last_assign)"
else
  pass "no 'instance config set' but instance.auto_start anywhere after the last assign"
fi

if grep -qE "instance assign AutoInstance 1( |\$)" "$CALL_LOG"; then
  pass "without a token file, clusterio-host-1 is addressed by the one host of that name (id 1)"
else
  fail "AutoInstance was not assigned to host id 1"
fi

if grep -qF "Command ran successfully" "$run_log"; then
  fail "clusterioctl's 'Command ran successfully' reached the seeding log"
  sed 's/^/    /' "$run_log" >&2
else
  pass "clusterioctl's no-result output is kept out of the seeding log"
fi

# A second run against the same cluster (the stub derives `instance list` from the
# calls already made) must create nothing.
cp "$CALL_LOG" "$WORK/rerun.log"
for state in assigned started; do
  [ ! -f "$CALL_LOG.$state" ] || cp "$CALL_LOG.$state" "$WORK/rerun.log.$state"
done
first_run_calls=$(wc -l < "$WORK/rerun.log")
set +e
env PATH="$WORK/bin:$PATH" CALL_LOG="$WORK/rerun.log" SEED_DATA_DIR="$WORK/seed-data" \
  TOKENS_DIR="$WORK/tokens" SEED_STATE_DIR="$WORK/state" STUB_HOSTS="$UPGRADED_HOSTS" \
  bash "$SEED_SCRIPT" "$WORK/config-control.json" 0 > "$WORK/rerun.out" 2>&1
rerun_rc=$?
set -e
tail -n +"$((first_run_calls + 1))" "$WORK/rerun.log" > "$WORK/rerun-only.log"
if [ "$rerun_rc" -eq 0 ] && [ "$(grep -c "instance create " "$WORK/rerun.log")" -eq 2 ] \
   && [ "$(grep -c "already exists" "$WORK/rerun.out")" -eq 2 ] \
   && ! grep -qE "instance (assign|save upload|start) " "$WORK/rerun-only.log"; then
  pass "a rerun skips both existing instances: no create, assign, save upload or start"
else
  fail "a rerun did not skip the existing instances (exit $rerun_rc)"
  sed 's/^/    /' "$WORK/rerun.out" >&2
  echo "  rerun calls:" >&2; sed 's/^/    /' "$WORK/rerun-only.log" >&2
fi

# ---------------------------------------------------------------------------
# Case 2 — the checker rejects the pre-fix order (teeth)
# ---------------------------------------------------------------------------
echo "=== Case 2: checker must reject the pre-fix order ==="
cat > "$WORK/old-order.log" <<'LOG'
--log-level error instance list
--log-level error instance create AutoInstance
--log-level error instance assign AutoInstance 1
--log-level error instance config set AutoInstance factorio.settings {}
--log-level error instance save upload AutoInstance /seed/world.zip
--log-level error instance start AutoInstance
LOG
if check_order "$WORK/old-order.log" AutoInstance yes >/dev/null 2>&1; then
  fail "checker accepted a log with config set AFTER assign — it has no teeth"
else
  pass "checker rejects config set after assign"
fi

# ---------------------------------------------------------------------------
# Case 3 — a silent harness break must be loud, not a vacuous pass
# ---------------------------------------------------------------------------
echo "=== Case 3: empty and partial logs must fail, not pass vacuously ==="
: > "$WORK/empty.log"
if check_order "$WORK/empty.log" AutoInstance yes >/dev/null 2>&1; then
  fail "checker accepted an EMPTY call log"
else
  pass "checker rejects an empty call log"
fi

cat > "$WORK/no-config.log" <<'LOG'
--log-level error instance create AutoInstance
--log-level error instance assign AutoInstance 1
--log-level error instance save upload AutoInstance /seed/world.zip
--log-level error instance start AutoInstance
LOG
if check_order "$WORK/no-config.log" AutoInstance yes >/dev/null 2>&1; then
  fail "checker accepted a log where instance.json was never applied at all"
else
  pass "checker rejects a log with no config push (instance.json silently skipped)"
fi

# ---------------------------------------------------------------------------
# Cases 4-7 — host addressing and start errors, one instance each
# ---------------------------------------------------------------------------
# fixture <dir> <instance> [host folder]: clusterio-host-1/<instance> (or that folder) with
# a save and no instance.json, so it auto-starts.
fixture() {
  local host="${3:-clusterio-host-1}"
  mkdir -p "$1/seed-data/hosts/$host/$2" "$1/tokens"
  : > "$1/seed-data/hosts/$host/$2/world.zip"
}
dump_run() { sed 's/^/    /' "$1/run.out" >&2; echo "  calls:" >&2; sed 's/^/    /' "$1/calls.log" >&2; }

echo "=== Case 4: the token file's host claim picks the host ==="
# Two hosts share the name and id 1 exists too: only the token can pick 933475968.
# EXPORT_HOST names the host number, so this host exports; the stubbed host reports
# the headless Factorio directory.
D="$WORK/case-token"
fixture "$D" TokenInstance
fake_token 933475968 > "$D/tokens/clusterio-host-1.token"
run_seed "$D" 1 EXPORT_HOST=1 \
  STUB_HOSTS='[{"name":"clusterio-host-1","id":1,"connected":true},{"name":"clusterio-host-1","id":933475968,"connected":true}]'
if [ "$run_rc" -eq 0 ] && grep -qE "instance assign TokenInstance 933475968( |\$)" "$D/calls.log"; then
  pass "instance assign receives the id the token file was issued for"
else
  fail "TokenInstance was not assigned to the token's host (exit $run_rc)"; dump_run "$D"
fi
if grep -qF "All hosts connected" "$D/run.out" && grep -qF "clusterio-host-1 (id 933475968)" "$D/run.out"; then
  pass "connected hosts are counted from the JSON host list; logs name the host and its id"
else
  fail "host wait or host log line is wrong"; dump_run "$D"
fi
if grep -qF "instance export-data TokenInstance" "$D/calls.log" \
   && grep -qE "host config list 933475968( |\$)" "$D/calls.log" \
   && grep -qFx "        /scripts/regenerate-export-data.sh TokenInstance" "$D/run.out" \
   && grep -qF "NOTE: host clusterio-host-1 (id 933475968) looks headless" "$D/run.out"; then
  pass "EXPORT_HOST=1 checks the host by id and names its instance in the headless retry command"
else
  fail "wrong export host, directory check or headless retry command"; dump_run "$D"
fi
if grep -qF "Command ran successfully" "$D/run.out"; then
  fail "clusterioctl's 'Command ran successfully' reached the seeding log"; dump_run "$D"
else
  pass "export-data's no-result output is kept out of the seeding log"
fi

# export_case <what> <expected line> <env assignments...>: the export says so, and the game
# starts all the same.
export_case() {
  local what="$1" expected="$2"; shift 2
  D="$WORK/case-export"
  fixture "$D" 'Export&Instance'
  run_seed "$D" 0 EXPORT_HOST=1 STUB_HOSTS="$UPGRADED_HOSTS" "$@"
  if [ "$run_rc" -eq 0 ] && grep -qF "$expected" "$D/run.out" && grep -qF "'Export&Instance' is running" "$D/run.out"; then
    pass "$what"
  else
    fail "$what: expected '$expected' and a running instance (exit $run_rc)"; dump_run "$D"
  fi
}
export_case "a failed export is reported with its reason" \
  "WARNING: export-data failed: [error] Factorio exited with 1" STUB_EXPORT_FAIL=1 STUB_EXPORT_ERR="[error] Factorio exited with 1"
if grep -qFx '        /scripts/regenerate-export-data.sh Export\&Instance' "$D/run.out"; then
  pass "a failed export prints a runnable command with the instance name escaped for Bash"
else
  fail "a failed export does not say how to repeat it"; dump_run "$D"
fi
export_case "an export that fails without a reason is not called a timeout" \
  "WARNING: export-data failed: clusterioctl exited 1 without a message" STUB_EXPORT_FAIL=1
export_case "an export that never answers is reported as that" \
  "WARNING: export-data failed: no answer within 2s" STUB_HANG="instance export-data" CTL_TRANSFER_TIMEOUT=2
export_case "a host that can't be asked for its Factorio directory is not taken for one with a client" \
  "so it is not known whether icons were exported" STUB_HOST_CONFIG_FAIL=1

echo "=== Case 5: no token file, a host has id N ==="
# The host with id 1 was renamed, so neither the token nor the name can pick it.
D="$WORK/case-number"
fixture "$D" NumberInstance
run_seed "$D" 0 STUB_HOSTS='[{"name":"renamed by operator","id":1,"connected":true},{"name":"clusterio-host-2","id":5,"connected":true}]'
if [ "$run_rc" -eq 1 ] && grep -qF "no registered host matches seed folder 'clusterio-host-1'" "$D/run.out" \
   && ! grep -qF "instance create" "$D/calls.log"; then
  pass "a different host with id 1 never gets the instances of clusterio-host-1"
else
  fail "the folder number was treated as a host id (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 6: no registered host matches the folder ==="
D="$WORK/case-unresolved"
fixture "$D" OrphanInstance
run_seed "$D" 0 STUB_HOSTS='[{"name":"clusterio-host-2","id":77,"connected":true}]'
if [ "$run_rc" -ne 0 ] && grep -qF "ERROR: no registered host matches seed folder 'clusterio-host-1'" "$D/run.out" \
   && ! grep -qF "instance create" "$D/calls.log"; then
  pass "unresolvable host: ERROR, non-zero exit, no instance created"
else
  fail "an unresolvable host was not reported as a failure (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 7: a start refused for missing plugin mods is not retried ==="
D="$WORK/case-mods"
fixture "$D" ModsInstance
MODS_ERR="[error] Error sending request: Mod pack Base Game 2.1 does not have the mods required by the loaded plugins. Plugin subspace_storage requires subspace_storage >= 1.99.0 (missing). Add the mods to the mod pack or set <plugin>.load_plugin to false for this instance."
started_at=$SECONDS
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_START_ERR="$MODS_ERR"
elapsed=$((SECONDS - started_at))
starts=$(grep -c "instance start ModsInstance" "$D/calls.log" || true)
if [ "$run_rc" -eq 0 ] && [ "$starts" -eq 1 ] && [ "$elapsed" -lt 60 ]; then
  pass "one start attempt, no 120s wait, and still only a WARNING (exit 0)"
else
  fail "start attempts: $starts, elapsed ${elapsed}s, exit $run_rc"; dump_run "$D"
fi
if grep -qF "WARNING: instance 'ModsInstance' cannot start" "$D/run.out" \
   && grep -qF "        $MODS_ERR" "$D/run.out"; then
  pass "the controller's refusal is printed, indented under the WARNING"
else
  fail "the required-mods error was not printed"; dump_run "$D"
fi

echo "=== Case 8: any other start failure is retried, then reported with its error ==="
D="$WORK/case-start"
fixture "$D" SlowInstance
START_ERR="[error] Error sending request: Host is not connected"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_START_ERR="$START_ERR" START_WAIT_SECONDS=8
starts=$(grep -c "instance start SlowInstance" "$D/calls.log" || true)
if [ "$run_rc" -eq 0 ] && [ "$starts" -ge 2 ] \
   && grep -qF "WARNING: instance 'SlowInstance' did not reach running within 8s" "$D/run.out" \
   && grep -qF "        $START_ERR" "$D/run.out"; then
  pass "the start is retried until the wait runs out, then the last error is printed (exit 0)"
else
  fail "start attempts: $starts, exit $run_rc, or the last start error is missing"; dump_run "$D"
fi

echo "=== Case 9: the controller does not list its hosts ==="
D="$WORK/case-nolist"
fixture "$D" UnlistedInstance
run_seed "$D" 0 STUB_HOSTS_FAIL=1
if [ "$run_rc" -ne 0 ] && grep -qF "ERROR: could not list the controller's hosts" "$D/run.out" \
   && ! grep -qF "no registered host matches" "$D/run.out" \
   && ! grep -qF "instance create" "$D/calls.log"; then
  pass "a failed host list is reported as such: non-zero exit, no instance created"
else
  fail "a failed host list was not reported correctly (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 10: a change the controller never answers is stopped at its time limit ==="
D="$WORK/case-hang"
fixture "$D" HungInstance
hang_started=$SECONDS
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_HANG="instance create" CTL_ACTION_TIMEOUT=2
if [ "$run_rc" -eq 1 ] && [ $((SECONDS - hang_started)) -lt 60 ] \
   && grep -qF "ERROR: instance create 'HungInstance' got no answer within 2s; stopped waiting" "$D/run.out" \
   && ! grep -qF "instance assign" "$D/calls.log"; then
  pass "a hung instance create ends at the limit, is reported, and nothing follows it (exit 1)"
else
  fail "a hung instance create was not stopped and reported (exit $run_rc, $((SECONDS - hang_started))s)"; dump_run "$D"
fi
# The stub's controller carried the create out, so the next run finds it without a host. It is
# noted as begun by seeding, so that run finishes it.
hung_calls=$(wc -l < "$D/calls.log")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
tail -n +"$((hung_calls + 1))" "$D/calls.log" > "$D/retry.log"
if [ "$run_rc" -eq 0 ] && [ "$(grep -c "instance create HungInstance" "$D/calls.log")" -eq 1 ] \
   && grep -qE "instance assign HungInstance 1( |\$)" "$D/retry.log" \
   && grep -qF "instance save upload HungInstance" "$D/retry.log" && grep -qF "instance start HungInstance" "$D/retry.log"; then
  pass "the next run creates no second instance and finishes the one it finds (exit 0)"
else
  fail "the run after an unanswered create did not finish the instance (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 11: a save upload the controller never answers uses the transfer limit ==="
D="$WORK/case-hang-upload"
fixture "$D" HungUpload
hang_started=$SECONDS
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_HANG="instance save upload" CTL_TRANSFER_TIMEOUT=2
if [ "$run_rc" -ne 0 ] && [ $((SECONDS - hang_started)) -lt 60 ] \
   && grep -qF "ERROR: save upload 'world.zip' -> 'HungUpload' got no answer within 2s; stopped waiting" "$D/run.out" \
   && ! grep -qF "instance start HungUpload" "$D/calls.log"; then
  pass "a hung save upload ends at the transfer limit and the instance is not started"
else
  fail "a hung save upload was not stopped and reported (exit $run_rc, $((SECONDS - hang_started))s)"; dump_run "$D"
fi

echo "=== Case 12: a host list the controller never answers does not hold up the wait for hosts ==="
D="$WORK/case-hang-hosts"
fixture "$D" WaitedInstance
hang_started=$SECONDS
run_seed "$D" 1 STUB_HANG="host list" CTL_LOOKUP_TIMEOUT=1 HOST_WAIT_SECONDS=3
if [ "$run_rc" -ne 0 ] && [ $((SECONDS - hang_started)) -lt 60 ] \
   && grep -qF "WARNING: Only 0 of 1 host(s) connected after waiting" "$D/run.out" \
   && grep -qF "ERROR: could not list the controller's hosts" "$D/run.out"; then
  pass "the wait for hosts ends at its deadline and the unanswered host list is reported"
else
  fail "a hung host list was not handled (exit $run_rc, $((SECONDS - hang_started))s)"; dump_run "$D"
fi

echo "=== Case 13: without an answer to instance list, nothing is created ==="
D="$WORK/case-nolist-instances"
fixture "$D" MaybeExists
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_INSTANCES_FAIL=1
if [ "$run_rc" -eq 1 ] \
   && grep -qF "ERROR: could not list the controller's instances, so cannot tell whether 'MaybeExists' exists. Not creating it." "$D/run.out" \
   && ! grep -qF "instance create" "$D/calls.log"; then
  pass "a failed instance list is a seeding failure and creates nothing"
else
  fail "an instance was created without knowing whether it exists (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 14: an instance list the controller never answers creates nothing either ==="
D="$WORK/case-hang-instances"
fixture "$D" MaybeHung
hang_started=$SECONDS
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_HANG="instance list" CTL_ACTION_TIMEOUT=2
if [ "$run_rc" -ne 0 ] && [ $((SECONDS - hang_started)) -lt 60 ] \
   && grep -qF "cannot tell whether 'MaybeHung' exists" "$D/run.out" \
   && ! grep -qF "instance create" "$D/calls.log"; then
  pass "an unanswered instance list ends at its limit and creates nothing"
else
  fail "an unanswered instance list led to a create (exit $run_rc, $((SECONDS - hang_started))s)"; dump_run "$D"
fi

echo "=== Case 15: an assign the controller refuses is an ordinary failure ==="
# The host can drop between the connection check and the assign.
D="$WORK/case-refused"
fixture "$D" Refused
ASSIGN_ERR="[error] Error sending request: Target host is not connected to the controller"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_ASSIGN_ERR="$ASSIGN_ERR"
if [ "$run_rc" -eq 1 ] && grep -qF "        $ASSIGN_ERR" "$D/run.out" \
   && ! grep -qE "instance (save upload|start) Refused" "$D/calls.log"; then
  pass "a refused assign is a seeding failure (exit 1) and nothing follows it"
else
  fail "a refused assign was not reported as a failure (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 16: no instance is created for a host that is not connected ==="
D="$WORK/case-offline"
fixture "$D" LateHost
printf '{\n\t"factorio.enable_whitelist": false\n}\n' > "$D/seed-data/hosts/clusterio-host-1/LateHost/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_OFFLINE=1
if [ "$run_rc" -eq 75 ] \
   && grep -qF "WARNING: host clusterio-host-1 (id 1) is not connected, so instance 'LateHost' is not created yet." "$D/run.out" \
   && ! grep -qE "instance (create|config set|assign|save upload|start) " "$D/calls.log"; then
  pass "host not connected: no create, config, assign, save upload or start; exit 75"
else
  fail "an instance was seeded for a host that is not connected, or the exit is not 75 (exit $run_rc)"; dump_run "$D"
fi
offline_calls=$(wc -l < "$D/calls.log")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && [ "$(grep -c "instance create LateHost" "$D/calls.log")" -eq 1 ] \
   && reasons=$(check_order "$D/calls.log" LateHost yes) \
   && [ "$(first_line "$D/calls.log" "instance create LateHost")" -gt "$offline_calls" ]; then
  pass "once the host is connected, the next run creates, configures, assigns, uploads and starts it in that order (exit 0)"
else
  fail "the run with the host connected did not seed the instance in order (exit $run_rc)"
  printf '%s\n' "${reasons:-}" >&2; dump_run "$D"
fi
seeded_calls=$(wc -l < "$D/calls.log")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
tail -n +"$((seeded_calls + 1))" "$D/calls.log" > "$D/third.log"
if [ "$run_rc" -eq 0 ] && grep -qF "Instance 'LateHost' already exists — skipping" "$D/run.out" \
   && ! grep -qE "instance (create|config set|assign|save upload|start) " "$D/third.log"; then
  pass "a third run skips it"
else
  fail "a third run did not skip the seeded instance (exit $run_rc)"; dump_run "$D"
fi

TWO_HOSTS='[{"name":"clusterio-host-1","id":1,"connected":true},{"name":"clusterio-host-2","id":2,"connected":true}]'

echo "=== Case 17: two hosts, one connected ==="
D="$WORK/case-one-offline"
fixture "$D" OnFirst
fixture "$D" OnSecond clusterio-host-2
run_seed "$D" 0 STUB_HOSTS="$TWO_HOSTS" STUB_OFFLINE=2
if [ "$run_rc" -eq 75 ] && reasons=$(check_order "$D/calls.log" OnFirst no) \
   && grep -qE "instance assign OnFirst 1( |\$)" "$D/calls.log" \
   && grep -qF "WARNING: host clusterio-host-2 (id 2) is not connected, so instance 'OnSecond' is not created yet." "$D/run.out" \
   && ! grep -qE "instance (create|config set|assign|save upload|start) OnSecond" "$D/calls.log"; then
  pass "the connected host's instance is seeded, the other is not created; exit 75"
else
  fail "two hosts, one connected: wrong calls or exit (exit $run_rc)"
  printf '%s\n' "${reasons:-}" >&2; dump_run "$D"
fi

echo "=== Case 18: a host that is not connected and an unrelated failure ==="
D="$WORK/case-offline-and-failure"
fixture "$D" BadUpload
fixture "$D" Waiting clusterio-host-2
run_seed "$D" 0 STUB_HOSTS="$TWO_HOSTS" STUB_OFFLINE=2 STUB_HANG="instance save upload" CTL_TRANSFER_TIMEOUT=2
if [ "$run_rc" -eq 1 ] \
   && grep -qF "ERROR: save upload 'world.zip' -> 'BadUpload' got no answer within 2s" "$D/run.out" \
   && grep -qF "instance 'Waiting' is not created yet." "$D/run.out" \
   && ! grep -qF "instance create Waiting" "$D/calls.log"; then
  pass "a failed save upload beside a host that is not connected exits 1, not 75"
else
  fail "a deferral plus another failure did not exit 1 (exit $run_rc)"; dump_run "$D"
fi

# Rows as clusterioctl 2.1.2 lists them.
echo "=== Case 19: an existing instance without a host is a failure and is left as it is ==="
D="$WORK/case-no-host"
fixture "$D" Orphaned
printf '{\n\t"factorio.enable_whitelist": false\n}\n' > "$D/seed-data/hosts/clusterio-host-1/Orphaned/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" \
  STUB_EXTRA_INSTANCE='{"name":"Orphaned","id":254111008,"status":"unassigned","startedAtMs":0,"updatedAtMs":0,"excludeFromStartAll":false,"isTemplate":false}'
if [ "$run_rc" -eq 1 ] \
   && grep -qF "ERROR: instance 'Orphaned' exists but has no host. Seeding leaves it as it is: assign it to a host by hand, or delete it and restart the controller so seeding creates it again." "$D/run.out" \
   && grep -qF "instance list" "$D/calls.log" \
   && ! grep -qE "instance (create|config set|assign|save upload|start|export-data) " "$D/calls.log"; then
  pass "no host: ERROR naming both remedies, nothing created, configured, assigned, uploaded or started; exit 1"
else
  fail "an existing instance without a host was touched or not reported (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 20: an existing instance whose host is not connected is skipped ==="
D="$WORK/case-host-offline"
fixture "$D" Assigned
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_OFFLINE=1 \
  STUB_EXTRA_INSTANCE='{"name":"Assigned","id":254111010,"assignedHost":1,"status":"unknown","factorioVersion":"latest","gamePort":34100,"startedAtMs":0}'
if [ "$run_rc" -eq 0 ] && grep -qF "Instance 'Assigned' already exists — skipping" "$D/run.out" \
   && ! grep -qF "is not connected" "$D/run.out" \
   && ! grep -qE "instance (create|config set|assign|save upload|start) " "$D/calls.log"; then
  pass "an instance with an offline host is skipped; exit 0"
else
  fail "an instance with an offline host was not skipped (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 21: an instance list answer that cannot be read creates nothing ==="
D="$WORK/case-garbage-instances"
fixture "$D" Unreadable
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_INSTANCES_GARBAGE=1
if [ "$run_rc" -eq 1 ] \
   && grep -qF "ERROR: could not read the controller's instance list (exit 2), so cannot tell whether 'Unreadable' exists. Not creating it." "$D/run.out" \
   && grep -qF "instance list" "$D/calls.log" \
   && ! grep -qE "instance (create|config set|assign|save upload|start)" "$D/calls.log"; then
  pass "an unreadable instance list is a seeding failure (exit 1): nothing is created, configured or assigned"
else
  fail "an unreadable instance list was read as an answer (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 22: a host list that cannot be read at the connection check creates nothing ==="
for late in garbage fail; do
  D="$WORK/case-late-hosts-$late"
  fixture "$D" Unchecked
  run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_HOSTS_LATE="$late"
  if [ "$run_rc" -eq 1 ] \
     && grep -qF "ERROR: could not read the controller's host list, so cannot tell whether host clusterio-host-1 (id 1) is connected. Not creating 'Unchecked'." "$D/run.out" \
     && ! grep -qF "could not list the controller's hosts" "$D/run.out" \
     && ! grep -qF "is not connected" "$D/run.out" \
     && ! grep -qE "instance (create|config set|assign|save upload|start)" "$D/calls.log"; then
    pass "$late host list at the check: ERROR, nothing created, exit 1 (not 75)"
  else
    fail "$late host list at the check was not an ordinary failure (exit $run_rc)"; dump_run "$D"
  fi
done


# ---------------------------------------------------------------------------
# Cases 23-32 — instance.json, and instances that a run did not finish
# ---------------------------------------------------------------------------
# config_of <dir> <instance>: the settings that were pushed, in order, without the time limit
# and the --config argument around them.
config_of() { sed -nE "s/^.*instance config set $2 (.*) --config .*$/\1/p" "$1/calls.log"; }
# new_calls <dir> <calls before>: what the last run asked for.
new_calls() { tail -n +"$(($2 + 1))" "$1/calls.log"; }
count_calls() { wc -l < "$1/calls.log"; }

echo "=== Case 23: every way to write the same JSON gives the same settings ==="
SETTINGS='{"instance.id": 7, "_warning": "x", "instance.auto_start": true, "factorio.settings": {"name": "It'"'"'s \"mine\"", "game_password": "p w"}, "factorio.enable_whitelist": false, "factorio.game_port": null, "factorio.mod_pack_id": 3, "global_chat.load_plugin": true, "factorio.sync_adminlist": "enabled"}'
WANTED='factorio.settings {"name":"It'"'"'s \"mine\"","game_password":"p w"}
factorio.enable_whitelist false
global_chat.load_plugin true
factorio.sync_adminlist enabled
instance.auto_start true'
for form in one-line pretty two-per-line no-final-newline utf16; do
  D="$WORK/case-json-$form"
  fixture "$D" Json
  FORM="$form" node -e '
    const value = JSON.parse(process.argv[1]);
    const text = {
      "one-line": JSON.stringify(value) + "\n",
      "pretty": JSON.stringify(value, null, "\t") + "\n",
      "two-per-line": JSON.stringify(value).replaceAll(",\"factorio.", ",\n\"factorio.") + "\n",
      "no-final-newline": JSON.stringify(value, null, 2),
      "utf16": "\uFEFF" + JSON.stringify(value, null, 2),
    }[process.env.FORM];
    require("fs").writeFileSync(process.argv[2], text, process.env.FORM === "utf16" ? "utf16le" : "utf8");
  ' "$SETTINGS" "$D/seed-data/hosts/clusterio-host-1/Json/instance.json"
  run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
  if [ "$run_rc" -eq 0 ] && [ "$(config_of "$D" Json)" = "$WANTED" ] && reasons=$(check_order "$D/calls.log" Json yes); then
    pass "$form: exactly the settings of the file, with their values"
  else
    fail "$form: other settings than in the file (exit $run_rc)"; printf '%s\n' "${reasons:-}" >&2
    diff <(printf '%s\n' "$WANTED") <(config_of "$D" Json) >&2 || true; dump_run "$D"
  fi
done

echo "=== Case 24: an instance.json that can't be used creates nothing, and correcting it is enough ==="
D="$WORK/case-bad-json"
fixture "$D" Typo
FILE="$D/seed-data/hosts/clusterio-host-1/Typo/instance.json"
for content in '{"instance.auto_start": false,}' '["a list"]' '{"instance.auto_start": "false"}'; do
  printf '%s\n' "$content" > "$FILE"
  run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
  if [ "$run_rc" -eq 1 ] && grep -qF "ERROR: $FILE can't be used, so instance 'Typo' is not seeded: " "$D/run.out" \
     && ! grep -qE "instance (create|config set|assign|save upload|start) " "$D/calls.log"; then
    pass "refused before anything is created: $content"
  else
    fail "not refused: $content (exit $run_rc)"; dump_run "$D"
  fi
done
echo '{"instance.auto_start": false}' > "$FILE"
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && grep -qF "instance save upload Typo" "$D/calls.log" && ! grep -qF "instance start Typo" "$D/calls.log"; then
  pass "the corrected file is seeded by the next run, and stays stopped as it says"
else
  fail "the corrected file was not seeded (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 25: a setting that Clusterio refuses holds the instance back until it is corrected ==="
D="$WORK/case-refused-setting"
fixture "$D" Private
FILE="$D/seed-data/hosts/clusterio-host-1/Private/instance.json"
echo '{"factorio.settings": {"game_password": "x"}, "factorio.game_port": "abc"}' > "$FILE"
REFUSAL="[error] Error sending request: Expected type of factorio.game_port to be number, not string"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_REFUSE=factorio.game_port STUB_REFUSE_ERR="$REFUSAL"
if [ "$run_rc" -eq 1 ] && grep -qF "ERROR: setting 'factorio.game_port' of 'Private' failed" "$D/run.out" && grep -qF "        $REFUSAL" "$D/run.out" \
   && ! grep -qE "instance (assign|save upload|start) " "$D/calls.log"; then
  pass "the reason is shown, and the instance gets no host and does not start (exit 1)"
else
  fail "a refused setting did not hold the instance back (exit $run_rc)"; dump_run "$D"
fi
echo '{"factorio.settings": {"game_password": "x"}, "factorio.game_port": 34100}' > "$FILE"
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && [ "$(grep -c "instance create Private" "$D/calls.log")" -eq 1 ] \
   && new_calls "$D" "$before" | grep -qF "instance config set Private factorio.game_port 34100" \
   && new_calls "$D" "$before" | grep -qF "instance start Private"; then
  pass "the next run applies the corrected settings to the same instance and starts it"
else
  fail "the next run did not continue with the instance (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 26: a setting of a plugin that is not there is a warning ==="
D="$WORK/case-unknown-plugin"
fixture "$D" OldName
echo '{"inventory_sync.load_plugin": false, "factorio.enable_whitelist": true}' > "$D/seed-data/hosts/clusterio-host-1/OldName/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_REFUSE=inventory_sync.load_plugin \
  STUB_REFUSE_ERR="[error] Error sending request: No field named 'inventory_sync.load_plugin'"
if [ "$run_rc" -eq 0 ] && grep -qF "WARNING: 'inventory_sync.load_plugin' in instance.json was not applied" "$D/run.out" \
   && grep -qF "instance config set OldName factorio.enable_whitelist true" "$D/calls.log" && grep -qF "instance start OldName" "$D/calls.log"; then
  pass "the other settings are applied and the instance starts (exit 0)"
else
  fail "a setting of a missing plugin stopped the instance (exit $run_rc)"; dump_run "$D"
fi
D="$WORK/case-unknown-core"
fixture "$D" CoreTypo
echo '{"factorio.setings": {"game_password": "x"}}' > "$D/seed-data/hosts/clusterio-host-1/CoreTypo/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_REFUSE=factorio.setings STUB_REFUSE_ERR="[error] Error sending request: No field named 'factorio.setings'"
if [ "$run_rc" -eq 1 ] && ! grep -qF "instance assign CoreTypo" "$D/calls.log"; then
  pass "a misspelled factorio.* setting is a failure, not a missing plugin"
else
  fail "a misspelled factorio.* setting was let through (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 27: a save that did not arrive is uploaded by the next run ==="
D="$WORK/case-upload-retry"
fixture "$D" World
: > "$D/seed-data/hosts/clusterio-host-1/World/second.zip"
echo '{"instance.auto_start": true}' > "$D/seed-data/hosts/clusterio-host-1/World/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="[error] Error uploading save: disk full"
if [ "$run_rc" -eq 1 ] && grep -qF "        [error] Error uploading save: disk full" "$D/run.out" \
   && ! grep -qF "instance start World" "$D/calls.log" && ! grep -qF "instance.auto_start" "$D/calls.log"; then
  pass "not started, and its host will not start it either: instance.auto_start is not set (exit 1)"
else
  fail "an instance without its saves can start (exit $run_rc)"; dump_run "$D"
fi
# One of the two arrives by hand of the stub's controller, unnoted: the upload was cut off.
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_SAVES="second.zip"
if [ "$run_rc" -eq 0 ] && ! new_calls "$D" "$before" | grep -qE "instance (create|assign) |instance save upload World .*second.zip" \
   && [ "$(new_calls "$D" "$before" | grep -c "instance save upload World .*world.zip")" -eq 1 ] \
   && new_calls "$D" "$before" | grep -qF "instance config set World instance.auto_start true" \
   && new_calls "$D" "$before" | grep -qF "instance start World"; then
  pass "the next run uploads only the missing save, then sets auto_start and starts it (exit 0)"
else
  fail "the next run did not finish the instance (exit $run_rc)"; dump_run "$D"
fi
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && grep -qF "Instance 'World' already exists — skipping" "$D/run.out" \
   && ! new_calls "$D" "$before" | grep -qE "instance (create|config set|assign|save upload|start) "; then
  pass "a finished instance is skipped from then on"
else
  fail "a finished instance was touched again (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 28: seeding never uploads over a world that somebody has played ==="
# The newest save is the one an instance loads.
for taken in other-save started; do
  D="$WORK/case-taken-$taken"
  fixture "$D" Played
  run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="[error] Error uploading save: disk full"
  extra=(STUB_SAVES=_autosave1.zip)
  if [ "$taken" = started ]; then echo Played >> "$D/calls.log.started"; extra=(STUB_SAVES=); fi
  before=$(count_calls "$D")
  run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" "${extra[@]}"
  if [ "$run_rc" -eq 0 ] && grep -qF "WARNING: a save of 'Played' never arrived, but somebody has started the instance or given it another save since then." "$D/run.out" \
     && ! new_calls "$D" "$before" | grep -qE "instance (create|config set|assign|save upload|start) "; then
    pass "$taken: left as it is, with a warning"
  else
    fail "$taken: seeding touched an instance that is in use (exit $run_rc)"; dump_run "$D"
  fi
done
D="$WORK/case-saves-unknown"
fixture "$D" Unknown
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="[error] Error uploading save: disk full"
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_SAVES_FAIL=1
if [ "$run_rc" -eq 1 ] && ! new_calls "$D" "$before" | grep -qE "instance (save upload|start) "; then
  pass "without a list of its saves nothing is uploaded (exit 1)"
else
  fail "seeding uploaded without knowing which saves are there (exit $run_rc)"; dump_run "$D"
fi

D="$WORK/case-last-step"
fixture "$D" LastStep
echo '{"instance.auto_start": true}' > "$D/seed-data/hosts/clusterio-host-1/LastStep/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_HANG="instance.auto_start" CTL_ACTION_TIMEOUT=2
cut_off=$run_rc
# The controller carried it out, so the host started the instance, which then saved itself.
echo LastStep >> "$D/calls.log.started"
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_SAVES=_autosave1.zip
if [ "$cut_off" -eq 1 ] && [ "$run_rc" -eq 0 ] && [ "$(grep -c "instance save upload LastStep" "$D/calls.log")" -eq 1 ] \
   && ! grep -qF "WARNING" "$D/run.out" && grep -qF "Instance 'LastStep' is running." "$D/run.out"; then
  pass "with all saves there, only the last step is repeated, without a warning"
else
  fail "an instance whose saves had arrived was not finished (exits $cut_off, $run_rc)"; dump_run "$D"
fi

echo "=== Case 28b: notes of an earlier run are checked against what is there ==="
DISK="[error] Error uploading save: disk full"
# The host was killed while it received the save: Clusterio leaves world.tmp.zip.
D="$WORK/case-cut-off"
fixture "$D" CutOff
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK"
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_SAVES=world.tmp.zip
if [ "$run_rc" -eq 0 ] && [ "$(grep -c "instance save upload CutOff" "$D/calls.log")" -eq 2 ] && grep -qF "instance start CutOff" "$D/calls.log"; then
  pass "a half-received save is not somebody else's: it is uploaded again and the instance starts"
else
  fail "a half-received save stopped the instance (exit $run_rc)"; dump_run "$D"
fi
# One save arrived, the other did not, and the instance was deleted or its host lost its data.
for lost in instance data; do
  D="$WORK/case-lost-$lost"
  fixture "$D" Lost
  : > "$D/seed-data/hosts/clusterio-host-1/Lost/zz-last.zip"
  run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK" STUB_UPLOAD_ONLY=zz-last.zip
  rm -f "$D/calls.log.saves"
  if [ "$lost" = instance ]; then : > "$D/calls.log"; rm -f "$D/calls.log.assigned"; fi
  before=$(count_calls "$D")
  run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
  if [ "$run_rc" -eq 0 ] && [ "$(new_calls "$D" "$before" | grep -oE "instance save upload Lost [^ ]*" | sed 's|.*/||' | tr '\n' ' ')" = "world.zip zz-last.zip " ]; then
    pass "after the $lost was lost, every save is uploaded again"
  else
    fail "a save was taken for uploaded after the $lost was lost (exit $run_rc)"; dump_run "$D"
  fi
done
# The newest save is loaded, so the first must not arrive after the second.
D="$WORK/case-order"
fixture "$D" Order
: > "$D/seed-data/hosts/clusterio-host-1/Order/zz-newest.zip"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK" STUB_UPLOAD_ONLY=world.zip
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && [ "$(cut -d' ' -f1 "$D/calls.log.saves" | tr '\n' ' ')" = "world.zip zz-newest.zip " ]; then
  pass "after a failure the saves still arrive in their order"
else
  fail "a retry changed which save is the newest (exit $run_rc)"; dump_run "$D"
fi
# A new map is called world.zip too.
D="$WORK/case-new-map"
fixture "$D" NewMap
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK"
echo NewMap >> "$D/calls.log.started"
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_SAVES=world.zip
if [ "$run_rc" -eq 0 ] && grep -qF "WARNING: a save of 'NewMap' never arrived" "$D/run.out"; then
  pass "a new map called world.zip is not taken for the seed save"
else
  fail "a new map passed for the seed save (exit $run_rc)"; dump_run "$D"
fi

# The same without a recorded start: the start failed after it had made the map.
D="$WORK/case-new-map-unstarted"
fixture "$D" NewMap2
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK"
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_SAVES=world.zip=5000
if [ "$run_rc" -eq 0 ] && grep -qF "WARNING: a save of 'NewMap2' never arrived" "$D/run.out" && ! new_calls "$D" "$before" | grep -qF "instance start"; then
  pass "a world.zip of another size is not taken for the seed save"
else
  fail "another world.zip passed for the seed save (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 28e: an unfinished instance that has lost its host ==="
# Unassigned by hand or by \`host revoke\`, or the controller was killed before it had saved.
lose_host() { rm -f "$1/calls.log.assigned"; }
D="$WORK/case-unassigned-settings"
fixture "$D" Forgot
echo '{"factorio.settings": {"game_password": "x"}}' > "$D/seed-data/hosts/clusterio-host-1/Forgot/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK"; lose_host "$D"
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && new_calls "$D" "$before" | grep -qF 'instance config set Forgot factorio.settings {"game_password":"x"}'; then
  pass "its settings are applied again, although they are noted as applied"
else
  fail "an instance was started without the settings that the controller had lost (exit $run_rc)"; dump_run "$D"
fi
for what in other-save started; do
  D="$WORK/case-unassigned-$what"
  fixture "$D" Mine
  run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK"; lose_host "$D"
  extra=(STUB_SAVES=mine.zip=77)
  if [ "$what" = started ]; then echo Mine >> "$D/calls.log.started"; extra=(STUB_SAVES=); fi
  before=$(count_calls "$D")
  run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" "${extra[@]}"
  if [ "$run_rc" -eq 0 ] && grep -qF "WARNING:" "$D/run.out" && ! new_calls "$D" "$before" | grep -qE "instance (save upload|start) "; then
    pass "$what: nothing is uploaded over it"
  else
    fail "$what: a seed save was uploaded over somebody's world (exit $run_rc)"; dump_run "$D"
  fi
done
D="$WORK/case-unassigned-data"
fixture "$D" Wiped
: > "$D/seed-data/hosts/clusterio-host-1/Wiped/zz-last.zip"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="$DISK" STUB_UPLOAD_ONLY=zz-last.zip; lose_host "$D"; rm -f "$D/calls.log.saves"
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && [ "$(new_calls "$D" "$before" | grep -c "instance save upload Wiped")" -eq 2 ]; then
  pass "with its host's data lost too, every save is uploaded again"
else
  fail "a save that is gone was taken for uploaded (exit $run_rc)"; dump_run "$D"
fi
D="$WORK/case-no-notes"
fixture "$D" NoNotes
: > "$WORK/not-a-folder"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" SEED_STATE_DIR="$WORK/not-a-folder/x"
if [ "$run_rc" -eq 1 ] && ! grep -qF "instance create" "$D/calls.log" && grep -qF "ERROR: could not write to" "$D/run.out"; then
  pass "without a place for its notes nothing is created"
else
  fail "an instance was created that could not be continued (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 28c: an unfinished instance keeps to its own host folder and its own settings ==="
D="$WORK/case-same-name"
fixture "$D" Twin
fixture "$D" Twin clusterio-host-2
run_seed "$D" 0 STUB_HOSTS="$TWO_HOSTS" STUB_UPLOAD_ERR="$DISK"
if [ "$run_rc" -eq 1 ] && [ "$(grep -c "instance save upload Twin" "$D/calls.log")" -eq 1 ] && ! grep -qF "clusterio-host-2/Twin/world.zip" "$D/calls.log"; then
  pass "the save of another host's folder is not uploaded into it"
else
  fail "two folders of the same name were mixed up (exit $run_rc)"; dump_run "$D"
fi
D="$WORK/case-assigned-by-hand"
fixture "$D" ByHand
echo '{"factorio.settings": {"game_password": "x"}}' > "$D/seed-data/hosts/clusterio-host-1/ByHand/instance.json"
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_REFUSE=factorio.settings STUB_REFUSE_ERR="[error] refused"
echo "ByHand 1" >> "$D/calls.log.assigned"
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && new_calls "$D" "$before" | grep -qF 'instance config set ByHand factorio.settings {"game_password":"x"}' \
   && new_calls "$D" "$before" | grep -qF "instance start ByHand"; then
  pass "an instance that was assigned by hand still gets its settings before it starts"
else
  fail "an instance started without its settings (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 28d: a run that is stopped while it starts the instance is finished by the next ==="
D="$WORK/case-killed-start"
fixture "$D" Killed
mkdir -p "$D/tokens"; : > "$D/calls.log"
env PATH="$WORK/bin:$PATH" CALL_LOG="$D/calls.log" SEED_DATA_DIR="$D/seed-data" TOKENS_DIR="$D/tokens" SEED_STATE_DIR="$D/state" \
  STUB_HOSTS="$UPGRADED_HOSTS" STUB_HANG="instance start" CTL_LOOKUP_TIMEOUT=30 bash "$SEED_SCRIPT" "$WORK/config-control.json" 0 > "$D/run.out" 2>&1 &
seed_pid=$!
for _ in $(seq 1 300); do grep -qF "instance start Killed" "$D/calls.log" && break; "$SLEEP" 0.1; done
kill -9 "$seed_pid"; wait "$seed_pid" 2>/dev/null || true
before=$(count_calls "$D")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
if [ "$run_rc" -eq 0 ] && new_calls "$D" "$before" | grep -qF "instance start Killed" && ! new_calls "$D" "$before" | grep -qE "instance (create|assign|save upload) "; then
  pass "only the start is repeated"
else
  fail "an instance that was never started counts as finished (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 29: an unfinished instance waits for its host like a new one ==="
D="$WORK/case-unfinished-offline"
fixture "$D" Half
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_UPLOAD_ERR="[error] Host is gone"
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" STUB_OFFLINE=1
if [ "$run_rc" -eq 75 ] && grep -qF "so seeding does not continue with instance 'Half' yet" "$D/run.out"; then
  pass "exit 75, so the background run continues with it"
else
  fail "an unfinished instance on a host that is not connected is not a deferral (exit $run_rc)"; dump_run "$D"
fi

echo "=== Case 30: a folder is matched by the host's name, with or without a number ==="
D="$WORK/case-own-name"
fixture "$D" East factory-east
run_seed "$D" 0 STUB_HOSTS='[{"name":"factory-east","id":555,"connected":true}]'
if [ "$run_rc" -eq 0 ] && grep -qE "instance assign East 555( |\$)" "$D/calls.log"; then
  pass "factory-east is seeded on the host of that name"
else
  fail "a host with a name of its own was not matched (exit $run_rc)"; dump_run "$D"
fi
waited=$SECONDS
run_seed "$D" 0 STUB_HOSTS='[{"name":"factory-east","id":555,"connected":false}]' HOST_WAIT_SECONDS=3
if [ "$run_rc" -eq 75 ] && [ $((SECONDS - waited)) -ge 3 ] && grep -qF "not connected: factory-east" "$D/run.out"; then
  pass "seeding waits for it, although HOST_COUNT does not count it (exit 75)"
else
  fail "seeding did not wait for a host with a name of its own (exit $run_rc)"; dump_run "$D"
fi
run_seed "$D" 1 STUB_HOSTS='[{"name":"factory-east","id":555,"connected":true}]' HOST_WAIT_SECONDS=1
if grep -qF "WARNING: Only 0 of 1 host(s) connected after waiting" "$D/run.out"; then
  pass "it does not stand in for a numbered host that HOST_COUNT expects"
else
  fail "a host with a name of its own was counted for a numbered one (exit $run_rc)"; dump_run "$D"
fi
run_seed "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS" HOST_WAIT_SECONDS=1
if [ "$run_rc" -eq 1 ] && grep -qF "ERROR: no registered host matches seed folder 'factory-east'" "$D/run.out"; then
  pass "a folder without its host is a failure, so renaming it is enough for the next start"
else
  fail "a folder that matches no host was skipped as if it was seeded (exit $run_rc)"; dump_run "$D"
fi

echo
if [ "$FAILURES" -gt 0 ]; then
  echo "seed ordering test: $FAILURES failure(s)" >&2
  exit 1
fi
echo "seed ordering test: all checks passed"
