#!/bin/bash
# seed-instances-order.test.sh
#
# Asserts seed-instances.sh never pushes instance config after `instance assign`,
# addresses each seed folder's host by the id its token names (falling back to the
# host's name, then id N), gives up at once on a start the controller refuses for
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

# check_order <log> <instance-name> <expect-config: yes|no>
# Echoes the reasons it rejected the log; returns 0 only if every rule holds.
check_order() {
  local log="$1" name="$2" expect_config="$3"
  local create assign upload start last_config rc=0

  create=$(first_line "$log" "instance create $name")
  assign=$(first_line "$log" "instance assign $name")
  upload=$(first_line "$log" "instance save upload $name")
  start=$(first_line "$log" "instance start $name")
  last_config=$(last_line "$log" "instance config set $name")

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

chmod +x "$WORK/bin/gosu" "$WORK/bin/npx"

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
  rm -f "$1/calls.log.assigned" "$1/calls.log.started"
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
    TOKENS_DIR="$dir/tokens" "$@" bash "$SEED_SCRIPT" "$WORK/config-control.json" "$count" > "$dir/run.out" 2>&1
  run_rc=$?
  set -e
}

# AutoInstance's instance.json has parseable fields, so config IS applied and the
# ordering has something to violate. NoConfigInstance is single-line JSON, which the
# script's line-based parser yields no fields from, and it stays stopped.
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

# A cluster set up before Clusterio 2.1: clusterio-host-1 has id 1. No token file.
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
late_config=$(last_line "$CALL_LOG" "instance config set NoConfigInstance")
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
last_any_config=$(last_line "$CALL_LOG" "instance config set ")
if [ -n "$last_any_config" ] && [ -n "$last_assign" ] && [ "$last_any_config" -gt "$last_assign" ]; then
  fail "some 'instance config set' (line $last_any_config) runs after the last assign (line $last_assign)"
else
  pass "no 'instance config set' anywhere after the last assign"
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
  TOKENS_DIR="$WORK/tokens" STUB_HOSTS="$UPGRADED_HOSTS" \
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
   && grep -qF "NOTE: host clusterio-host-1 (id 933475968) looks headless" "$D/run.out"; then
  pass "EXPORT_HOST=1 exports from clusterio-host-1 and checks that host's directory by its id"
else
  fail "the export host was not matched by number or not checked by id"; dump_run "$D"
fi
if grep -qF "Command ran successfully" "$D/run.out"; then
  fail "clusterioctl's 'Command ran successfully' reached the seeding log"; dump_run "$D"
else
  pass "export-data's no-result output is kept out of the seeding log"
fi

echo "=== Case 5: no token file, a host has id N ==="
# The host with id 1 was renamed, so neither the token nor the name can pick it.
D="$WORK/case-number"
fixture "$D" NumberInstance
run_seed "$D" 0 STUB_HOSTS='[{"name":"renamed by operator","id":1,"connected":true},{"name":"clusterio-host-2","id":5,"connected":true}]'
if [ "$run_rc" -eq 0 ] && grep -qE "instance assign NumberInstance 1( |\$)" "$D/calls.log"; then
  pass "clusterio-host-1 falls back to the host with id 1"
else
  fail "NumberInstance was not assigned to host id 1 (exit $run_rc)"; dump_run "$D"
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
# The stub's controller carried the create out, so the next run finds it without a host.
hung_calls=$(wc -l < "$D/calls.log")
run_seed_again "$D" 0 STUB_HOSTS="$UPGRADED_HOSTS"
tail -n +"$((hung_calls + 1))" "$D/calls.log" > "$D/retry.log"
if [ "$run_rc" -eq 1 ] && [ "$(grep -c "instance create HungInstance" "$D/calls.log")" -eq 1 ] \
   && grep -qF "ERROR: instance 'HungInstance' exists but has no host." "$D/run.out" \
   && ! grep -qE "instance (config set|assign|save upload|start) " "$D/retry.log"; then
  pass "the next run creates no second instance and reports the one without a host (exit 1)"
else
  fail "the run after an unanswered create did not report the instance without a host (exit $run_rc)"; dump_run "$D"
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

echo
if [ "$FAILURES" -gt 0 ]; then
  echo "seed ordering test: $FAILURES failure(s)" >&2
  exit 1
fi
echo "seed ordering test: all checks passed"
