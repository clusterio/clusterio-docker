#!/bin/bash
# seed-instances.sh
# Creates, assigns, configures, uploads saves, and optionally starts seeded instances.
#
# Expected environment / arguments:
#   $1 = CONTROL_CONFIG  (path to config-control.json)
#   $2 = HOST_COUNT      (number of expected hosts)
#
# Reads from: /clusterio/seed-data/hosts/<hostname>/<instance>/
#   - *.zip          → uploaded as saves
#   - instance.json  (optional) → native Clusterio instance config
#
# instance.json is the standard Clusterio InstanceConfig format, read by instance-config.cjs.
# Fields that are environment-specific (IDs, tokens, assigned host) are skipped. All other
# fields are applied via `clusterioctl instance config set`.
#
# An instance that seeding has begun and not finished has a file in SEED_STATE_DIR. The next
# run continues with it, and until it is finished it does not start by itself.
# Exit status: 0 when every instance is seeded or skipped; 75 when every failure is an
# instance not created because its host is not connected; 1 for any other failure.

set -eo pipefail

CONTROL_CONFIG="$1"
HOST_COUNT="${2:-0}"

# HEADLESS_FACTORIO_DIR and host_factorio_dir, shared with regenerate-export-data.sh.
# It also sets SCRIPT_LIB_DIR, where ctl-json.cjs and host-token.cjs live.
# shellcheck source=scripts/export-host-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/export-host-lib.sh"
# Overridable so the ordering test (tests/seed-instances-order.test.sh) can point
# the script at a fixture tree. Production always uses the mounted default.
SEED_DATA_DIR="${SEED_DATA_DIR:-/clusterio/seed-data}"
TOKENS_DIR="${TOKENS_DIR:-/clusterio/tokens}"
# One file per unfinished instance, named like it, with these lines:
#   host FOLDER       the seed folder it belongs to
#   settings applied  once instance.json was applied completely
#   uploading NAME    a save of seeding's that has not arrived
#   uploaded NAME     one that has; the last line about a save counts
# Lines are only added, so a run that is killed while writing loses none.
SEED_STATE_DIR="${SEED_STATE_DIR:-/clusterio/data/.seed-unfinished}"
# How long an auto-started instance gets to reach "running". Overridable for the same test.
START_WAIT_SECONDS="${START_WAIT_SECONDS:-120}"
# How long seeding polls for HOST_COUNT hosts to connect, HOST_POLL_SECONDS apart, before it
# carries on. A poll in progress at that moment still finishes.
HOST_WAIT_SECONDS="${HOST_WAIT_SECONDS:-75}"
HOST_POLL_SECONDS="${HOST_POLL_SECONDS:-2}"
# Time limits, in seconds, for clusterioctl calls. clusterioctl has no client-side timeout
# and waits forever on a controller that does not answer, so every call that contacts the
# controller runs under `timeout` (pinned by tests/ctl-timeout.test.cjs). Read from the
# environment so the tests can shorten them; they are not documented settings.
#   lookup    read-only queries, and the start attempt the start loop repeats
#   action    changes the controller answers once it has applied them, and the one
#             query whose answer decides whether an instance already exists
#   transfer  save uploads and export-data
CTL_LOOKUP_TIMEOUT="${CTL_LOOKUP_TIMEOUT:-25}"
CTL_ACTION_TIMEOUT="${CTL_ACTION_TIMEOUT:-60}"
CTL_TRANSFER_TIMEOUT="${CTL_TRANSFER_TIMEOUT:-300}"

# Count of operations that failed. Seeding continues past a failure (one bad
# instance must not strand the others) but the script exits non-zero so the
# caller can decline to write .seed-complete and retry on the next start.
SEED_FAILURES=0
# The failures that are an instance not created because its host is not connected.
SEED_DEFERRALS=0

# ---------------------------------------------------------------------------
# Run a clusterioctl seeding command, surfacing its stderr when it fails.
#
# These calls used to be `... 2>/dev/null || true`, which discarded BOTH the exit
# status and the diagnostic. A failed `instance create` then let assign, upload
# and start run against an instance that did not exist — each of those swallowed
# too — so the only symptom was the 120s start-loop timeout, by which point the
# real error was unrecoverable.
# ---------------------------------------------------------------------------
ctl_seed() { ctl_seed_within "$CTL_ACTION_TIMEOUT" "$@"; }

# ctl_seed_within <seconds> <what> <clusterioctl arguments...>
ctl_seed_within() {
  local limit="$1" what="$2" rc=0; shift 2
  ctl_run "$limit" "$@" || rc=$?
  [ "$rc" -eq 0 ] || seed_failed "$what" "$limit" "$rc"
  return "$rc"
}

# ctl_run <seconds> <clusterioctl arguments...>: leaves the error text in CTL_ERR.
ctl_run() {
  local limit="$1" rc=0; shift
  # 2>&1 >/dev/null keeps stderr and drops stdout: the table output is noise
  # here, the error text is the whole point.
  CTL_ERR=$(timeout -k 5 "$limit" gosu clusterio npx clusterioctl --log-level error "$@" \
    --config "$CONTROL_CONFIG" 2>&1 >/dev/null) || rc=$?
  return "$rc"
}

# seed_failed <what> <seconds> <exit status>: reports a failed ctl_run and counts it.
seed_failed() {
  local what="$1" limit="$2" rc="$3"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    # timeout's own statuses: stopped at the limit (124), or killed after ignoring that (137).
    # Only the client was cut off: the controller may have carried the command out.
    echo "      ERROR: $what got no answer within ${limit}s; stopped waiting. The controller may still have applied it." >&2
  else
    echo "      ERROR: $what failed (exit $rc)" >&2
    if [ -n "$CTL_ERR" ]; then
      printf '        %s\n' "$CTL_ERR" >&2
    else
      echo "        (command produced no error output)" >&2
    fi
  fi
  SEED_FAILURES=$((SEED_FAILURES + 1))
}

if [ ! -d "$SEED_DATA_DIR/hosts" ]; then
  echo "No seed-data/hosts directory found, skipping instance seeding."
  exit 0
fi

# ---------------------------------------------------------------------------
# Wait for all hosts to connect
# ---------------------------------------------------------------------------
wait_for_hosts() {
  local expected="$1" connected=0 hosts missing="" folder
  # Seed folders of hosts that HOST_COUNT does not count, because they have a name of their own.
  local own_names=()
  for folder in "$SEED_DATA_DIR/hosts"/*/; do
    folder=$(basename "$folder")
    if [ -d "$SEED_DATA_DIR/hosts/$folder" ] && ! [[ "$folder" =~ ^clusterio-host-[0-9]+$ ]]; then own_names+=("$folder"); fi
  done

  if [ "$expected" -le 0 ] && [ ${#own_names[@]} -eq 0 ]; then
    return 0
  fi

  echo "Waiting up to ${HOST_WAIT_SECONDS}s for $expected host(s)${own_names[*]:+ and ${own_names[*]}} to connect..."
  # A wall-clock deadline (SECONDS is bash's elapsed timer), not a count of polls: one
  # poll can itself take up to the lookup limit. Polled, because only the controller knows,
  # and clusterioctl can only be asked.
  local deadline=$((SECONDS + HOST_WAIT_SECONDS))
  while :; do
    hosts=$(timeout -k 5 "$CTL_LOOKUP_TIMEOUT" gosu clusterio npx clusterioctl --log-level error host list --output json \
      --config "$CONTROL_CONFIG" 2>/dev/null) || hosts="[]"
    connected=$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" connected-hosts <<<"$hosts" 2>/dev/null) || connected=0
    missing=$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" not-connected "${own_names[@]}" <<<"$hosts" 2>/dev/null) || missing="${own_names[*]}"

    # HOST_COUNT does not count the hosts with a name of their own.
    connected=$((connected - ${#own_names[@]} + $(wc -w <<<"$missing")))
    if [ "$connected" -ge "$expected" ] && [ -z "$missing" ]; then
      echo "All hosts connected"
      return 0
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      break
    fi
    sleep "$HOST_POLL_SECONDS"
  done

  echo "WARNING: Only $connected of $expected host(s) connected after waiting${missing:+; not connected: $missing}"
}

# ---------------------------------------------------------------------------
# resolve_host_id <host-name> <host-number>
# Prints the id clusterioctl addresses a seed folder's host by. Since Clusterio 2.1
# the controller picks host ids and host names need not be unique, so the folder
# name alone is not an address: the id the host's token file was issued for wins,
# then a host only that one has the name, then id N for clusterio-host-N (clusters
# set up before 2.1). Returns 1 when none of these names a registered host, 2 when
# the controller did not list its hosts.
# ---------------------------------------------------------------------------
resolve_host_id() {
  local name="$1" number="$2" token_id="" hosts
  if [ -f "$TOKENS_DIR/$name.token" ]; then
    token_id=$(node "$SCRIPT_LIB_DIR/host-token.cjs" id "$TOKENS_DIR/$name.token" 2>/dev/null) || token_id=""
  fi
  hosts=$(timeout -k 5 "$CTL_LOOKUP_TIMEOUT" gosu clusterio npx clusterioctl --log-level error host list --output json \
    --config "$CONTROL_CONFIG" 2>/dev/null) || return 2
  node "$SCRIPT_LIB_DIR/ctl-json.cjs" resolve-host "$name" "$token_id" "$number" <<<"$hosts" 2>/dev/null
}

# ---------------------------------------------------------------------------
# What seeding has begun and not finished. Written as clusterio, who owns the data volume.
# ---------------------------------------------------------------------------
# begin_unfinished <instance> <host folder>: starts over, without what an earlier instance of
# that name left.
begin_unfinished() { gosu clusterio mkdir -p "$SEED_STATE_DIR" && echo "host $2" | gosu clusterio tee "$SEED_STATE_DIR/$1" >/dev/null; }
# is_unfinished <instance> <host folder>: the same name in another host's folder is not ours.
is_unfinished() { [ -f "$SEED_STATE_DIR/$1" ] && has_note "$1" "host $2"; }
end_unfinished() { gosu clusterio rm -f "$SEED_STATE_DIR/$1"; }
note() { echo "$2" | gosu clusterio tee -a "$SEED_STATE_DIR/$1" >/dev/null; }
has_note() { grep -qxF -- "$2" "$SEED_STATE_DIR/$1"; }
has_arrived() { [ "$(grep -xF -e "uploading $2" -e "uploaded $2" "$SEED_STATE_DIR/$1" | tail -n 1)" = "uploaded $2" ]; }

# ---------------------------------------------------------------------------
# apply_instance_config <instance> <instance.json>
# Returns 1 when Clusterio refused a setting of its own. A setting of a plugin that this
# cluster does not have is only reported: it changes nothing that runs here.
# ---------------------------------------------------------------------------
apply_instance_config() {
  local instance_name="$1" config_file="$2"
  local applied=0 rc refused=0 field value

  echo "      Applying instance.json configuration..."
  while IFS= read -r -d '' field && IFS= read -r -d '' value; do
    rc=0
    ctl_run "$CTL_ACTION_TIMEOUT" instance config set "$instance_name" "$field" "$value" || rc=$?
    if [ "$rc" -eq 0 ]; then
      applied=$((applied + 1))
    elif [[ "$CTL_ERR" == *"No field named '$field'"* && "$field" != instance.* && "$field" != factorio.* ]]; then
      echo "        WARNING: '$field' in instance.json was not applied: this cluster has no plugin with that setting" >&2
    else
      seed_failed "setting '$field' of '$instance_name'" "$CTL_ACTION_TIMEOUT" "$rc"
      refused=$((refused + 1))
    fi
  done < <(gosu clusterio node "$SCRIPT_LIB_DIR/instance-config.cjs" settings "$config_file")

  echo "      Applied $applied config field(s)"
  [ "$refused" -eq 0 ]
}

# ---------------------------------------------------------------------------
# upload_saves <instance> <instance folder>
# Uploads the saves that have not arrived yet. Stops at the first that fails: an instance loads
# its newest save, so they have to arrive in the same order as in a run without a failure.
# ---------------------------------------------------------------------------
upload_saves() {
  local instance_name="$1" instance_dir="$2" save_file save_name
  for save_file in "${instance_dir}"*.zip; do
    [ -f "$save_file" ] || continue
    save_name=$(basename "$save_file")
    if has_arrived "$instance_name" "$save_name"; then continue; fi
    echo "      Uploading save: $save_name (waits up to ${CTL_TRANSFER_TIMEOUT}s for the controller)"
    note "$instance_name" "uploading $save_name"
    ctl_seed_within "$CTL_TRANSFER_TIMEOUT" "save upload '$save_name' -> '$instance_name'" \
      instance save upload "$instance_name" "$save_file" || return 1
    note "$instance_name" "uploaded $save_name"
  done
}

# ---------------------------------------------------------------------------
# check_saves <instance> <instance folder> <true|false: was it ever started?>
# For an unfinished instance of an earlier run. Corrects the notes to the saves that are there,
# sets SAVE_MISSING when one still has to be uploaded and OTHER_SAVE when the instance has a
# save that is not seeding's. Returns 1 when its saves can't be listed.
# ---------------------------------------------------------------------------
check_saves() {
  local instance_name="$1" instance_dir="$2" was_started="$3" list names name save_file
  SAVE_MISSING=false OTHER_SAVE=false
  list=$(timeout -k 5 "$CTL_LOOKUP_TIMEOUT" gosu clusterio npx clusterioctl --log-level error instance save list "$instance_name" --output json \
    --config "$CONTROL_CONFIG" 2>/dev/null) || return 1
  # A host that is stopped while it receives a save leaves NAME.tmp.zip behind. Clusterio never
  # loads such a file either.
  names=$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" names <<<"$list" 2>/dev/null) || return 1
  names=$(grep -v '\.tmp\.zip$' <<<"$names" || true)
  while IFS= read -r name; do
    if [ -n "$name" ] && ! has_note "$instance_name" "uploading $name"; then OTHER_SAVE=true; fi
  done <<<"$names"
  for save_file in "${instance_dir}"*.zip; do
    [ -f "$save_file" ] || continue
    name=$(basename "$save_file")
    # Clusterio gives a save its name once it is complete. But a new map is called world.zip too:
    # after a start only the note says whether the seed save had arrived, and before one a file
    # of another size is not it.
    if [ "$was_started" = false ] && has_note "$instance_name" "uploading $name"; then
      if has_arrived "$instance_name" "$name" && grep -qxF -- "$name" <<<"$names"; then
        :
      elif [ "$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" save-size "$name" <<<"$list" 2>/dev/null)" = "$(stat -c %s "$save_file")" ]; then
        note "$instance_name" "uploaded $name"
      elif grep -qxF -- "$name" <<<"$names"; then
        OTHER_SAVE=true
      else
        note "$instance_name" "uploading $name"
      fi
    fi
    if ! has_arrived "$instance_name" "$name"; then SAVE_MISSING=true; fi
  done
}

seed_instance() {
  local instance_dir="$1"
  local host_id="$2"
  local host_number="$3"
  local host_name="$4"
  local host_label="host $4 (id $2)"
  local instance_name
  instance_name=$(basename "$instance_dir")
  local config_file="${instance_dir}instance.json" auto_start_setting=""

  # Idempotency check: skip an instance with this name that already has a host. The controller
  # accepts a second instance of the same name, so without an answer nothing is created:
  # the failure withholds .seed-complete and the next start asks again.
  local instances
  if ! instances=$(timeout -k 5 "$CTL_ACTION_TIMEOUT" gosu clusterio npx clusterioctl --log-level error instance list --output json \
       --config "$CONTROL_CONFIG" 2>/dev/null); then
    echo "    ERROR: could not list the controller's instances, so cannot tell whether '$instance_name' exists. Not creating it." >&2
    SEED_FAILURES=$((SEED_FAILURES + 1))
    return 1
  fi
  # ctl-json.cjs exits 0 when it exists, 1 when it does not, otherwise the answer is unreadable.
  local probe_rc=0 assigned_host=""
  node "$SCRIPT_LIB_DIR/ctl-json.cjs" instance "$instance_name" id <<<"$instances" >/dev/null 2>&1 || probe_rc=$?
  if [ "$probe_rc" -eq 0 ]; then
    assigned_host=$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" instance "$instance_name" assignedHost <<<"$instances" 2>/dev/null) || probe_rc=2
  fi
  local resuming=false
  if [ "$probe_rc" -eq 0 ] && is_unfinished "$instance_name" "$host_name"; then
    resuming=true
  elif [ "$probe_rc" -eq 0 ] && [ -n "$assigned_host" ]; then
    echo "    Instance '$instance_name' already exists — skipping"
    return 0
  elif [ "$probe_rc" -eq 0 ]; then
    echo "    ERROR: instance '$instance_name' exists but has no host. Seeding leaves it as it is: assign it to a host by hand, or delete it and restart the controller so seeding creates it again." >&2
    SEED_FAILURES=$((SEED_FAILURES + 1))
    return 1
  elif [ "$probe_rc" -ne 1 ]; then
    echo "    ERROR: could not read the controller's instance list (exit $probe_rc), so cannot tell whether '$instance_name' exists. Not creating it." >&2
    SEED_FAILURES=$((SEED_FAILURES + 1))
    return 1
  fi

  # Read before anything is created: a mistake in the file is corrected there, and the next
  # run then starts from the beginning.
  if [ -f "$config_file" ]; then
    local parse_err
    parse_err=$(mktemp)
    if ! auto_start_setting=$(gosu clusterio node "$SCRIPT_LIB_DIR/instance-config.cjs" auto-start "$config_file" 2>"$parse_err"); then
      echo "    ERROR: $config_file can't be used, so instance '$instance_name' is not seeded: $(cat "$parse_err")" >&2
      rm -f "$parse_err"
      SEED_FAILURES=$((SEED_FAILURES + 1))
      return 1
    fi
    rm -f "$parse_err"
  fi

  # Only for a connected host: the controller refuses to assign to one that is not connected.
  local hosts connected_rc=0
  hosts=$(timeout -k 5 "$CTL_LOOKUP_TIMEOUT" gosu clusterio npx clusterioctl --log-level error host list --output json \
    --config "$CONTROL_CONFIG" 2>/dev/null) || connected_rc=2
  [ "$connected_rc" -ne 0 ] || node "$SCRIPT_LIB_DIR/ctl-json.cjs" host-connected "$host_id" <<<"$hosts" >/dev/null 2>&1 || connected_rc=$?
  if [ "$connected_rc" -eq 1 ]; then
    if [ "$resuming" = false ]; then
      echo "    WARNING: $host_label is not connected, so instance '$instance_name' is not created yet." >&2
    else
      echo "    WARNING: $host_label is not connected, so seeding does not continue with instance '$instance_name' yet." >&2
    fi
    SEED_DEFERRALS=$((SEED_DEFERRALS + 1))
    SEED_FAILURES=$((SEED_FAILURES + 1))
    return 1
  elif [ "$connected_rc" -ne 0 ]; then
    echo "    ERROR: could not read the controller's host list, so cannot tell whether $host_label is connected. Not creating '$instance_name'." >&2
    SEED_FAILURES=$((SEED_FAILURES + 1))
    return 1
  fi

  local was_started=false instance_status=""
  if [ "$resuming" = true ]; then
    echo "    Continuing with instance '$instance_name', which an earlier start did not finish"
    local started_at
    started_at=$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" instance "$instance_name" startedAtMs <<<"$instances" 2>/dev/null) || true
    instance_status=$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" instance "$instance_name" status <<<"$instances" 2>/dev/null) || true
    if [ "${started_at:-0}" != 0 ] || [ "$instance_status" = running ] || [ "$instance_status" = starting ]; then was_started=true; fi
    if [ "$was_started" = true ] && [ -z "$assigned_host" ]; then
      echo "      WARNING: '$instance_name' was started before seeding had finished it, and has no host now. Seeding leaves it as it is: assign it to a host by hand." >&2
      end_unfinished "$instance_name"
      return 0
    fi
  else
    echo "    Creating instance: $instance_name"
    # Noted first: a run that is stopped right after the create must recognise it as its own.
    if ! begin_unfinished "$instance_name" "$host_name"; then
      echo "      ERROR: could not write to $SEED_STATE_DIR (is the disk full?), so '$instance_name' is not created: a start that is interrupted could not be continued." >&2
      SEED_FAILURES=$((SEED_FAILURES + 1))
      return 1
    fi
    # Everything below depends on it existing, so bail out of this instance rather than
    # running assign/upload/start against nothing.
    local create_rc=0
    ctl_seed "instance create '$instance_name'" instance create "$instance_name" || create_rc=$?
    if [ "$create_rc" -ne 0 ]; then
      echo "      Skipping remaining steps for '$instance_name' — it was not created." >&2
      # Without an answer the controller may still create it, so that one stays noted.
      if [ "$create_rc" -ne 124 ] && [ "$create_rc" -ne 137 ]; then end_unfinished "$instance_name"; fi
      return 1
    fi
  fi

  # Applied while the instance is still UNASSIGNED: config pushed to an ASSIGNED
  # instance reaches its host with notify=true and can fault a host that is starting it.
  # Assign then delivers the finished config once, with notify=false.
  # Order pinned by tests/seed-instances-order.test.sh. Only an instance that somebody assigned
  # by hand before its settings were complete gets them later, and not once it was started.
  # Without a host they are applied again, also if they are noted: the controller saves its
  # database only at intervals, so one that was killed can have lost them. A database that
  # knows the host was saved after the settings.
  if [ -z "$assigned_host" ] || ! has_note "$instance_name" "settings applied"; then
    if [ "$was_started" = true ]; then
      echo "      WARNING: '$instance_name' was started before all settings of $config_file were applied. Seeding leaves it as it is: apply the missing ones by hand." >&2
      end_unfinished "$instance_name"
      return 0
    fi
    if [ -f "$config_file" ] && ! apply_instance_config "$instance_name" "$config_file"; then
      echo "      Skipping remaining steps for '$instance_name': it would run without the settings above. Correct $config_file and restart the controller; seeding then continues with it." >&2
      return 1
    fi
    note "$instance_name" "settings applied"
  fi

  if [ -z "$assigned_host" ]; then
    # Assign to host. An unassigned instance cannot start, so the same applies.
    echo "      Assigning to $host_label"
    ctl_seed "instance assign '$instance_name' -> host $host_id" \
      instance assign "$instance_name" "$host_id" || {
      echo "      Skipping remaining steps for '$instance_name' — it is not assigned to a host." >&2
      return 1
    }

    # auto_pause foot-gun visibility: a headless server with Factorio's default
    # auto_pause=true pauses at 0 players, silently freezing on_tick plugin
    # pipelines while RCON keeps answering. Not enforced (game semantics belong
    # to the consumer) — but made visible (docs/seed-data.md).
    if [ ! -f "$config_file" ] || ! grep -q '"auto_pause"' "$config_file"; then
      echo "      INFO: '$instance_name' has no explicit auto_pause setting — headless servers pause at 0 players, freezing on_tick plugins (see docs/seed-data.md)"
    fi
  fi

  if [ "$resuming" = true ]; then
    if ! check_saves "$instance_name" "$instance_dir" "$was_started"; then
      echo "      ERROR: could not list the saves of '$instance_name', so seeding does not continue with it." >&2
      SEED_FAILURES=$((SEED_FAILURES + 1))
      return 1
    fi
    # A save uploaded now would be the newest one, which is the one an instance loads: uploading
    # into an instance that somebody has played on would bring back the old world.
    if [ "$SAVE_MISSING" = true ] && { [ "$OTHER_SAVE" = true ] || [ "$was_started" = true ]; }; then
      echo "      WARNING: a save of '$instance_name' never arrived, but somebody has started the instance or given it another save since then. Seeding leaves it as it is and uploads nothing more to it." >&2
      end_unfinished "$instance_name"
      return 0
    fi
  fi

  # An instance without its save starts on a new map: a wrong world that looks healthy. So it
  # is not started here, and its host does not start it either, because instance.auto_start is
  # set only once all saves are there.
  if ! upload_saves "$instance_name" "$instance_dir"; then
    echo "      NOT starting '$instance_name': a save is missing, so it would create a new world. The next start of the controller uploads it again, as long as nobody has started the instance or given it another save." >&2
    return 1
  fi

  # The one setting that follows the assign. A host reads it when it starts, and nothing reacts
  # to a change of it, so it can't fault a host that is starting the instance.
  if [ -n "$auto_start_setting" ]; then
    ctl_seed "setting 'instance.auto_start' of '$instance_name'" \
      instance config set "$instance_name" instance.auto_start "$auto_start_setting" || return 1
  fi

  # The host of an instance with instance.auto_start may have started it already.
  if [ "$resuming" = true ] && [ "$instance_status" = running ]; then
    echo "      Instance '$instance_name' is running."
    end_unfinished "$instance_name"
    return 0
  fi

  local auto_start="${auto_start_setting:-true}"
  if [ "$auto_start" = "true" ]; then
    # Export game data before starting if this host is the designated export host.
    # EXPORT_HOST env var specifies which host number (clusterio-host-N) has the
    # full game client. Set to 0 or empty to skip export entirely.
    if [ -n "${EXPORT_HOST:-}" ] && [ "${EXPORT_HOST:-0}" != "0" ] \
       && [ "$host_number" = "$EXPORT_HOST" ] \
       && [ "${_EXPORT_DONE:-}" != "true" ]; then
      echo "      Exporting game data ($host_label is the designated export host; waits up to ${CTL_TRANSFER_TIMEOUT}s)..."
      local _export_rc=0 _retry_cmd
      # The instance name comes from a directory and can contain spaces or shell operators.
      printf -v _retry_cmd '/scripts/regenerate-export-data.sh %q' "$instance_name"
      ctl_run "$CTL_TRANSFER_TIMEOUT" instance export-data "$instance_name" || _export_rc=$?
      if [ "$_export_rc" -eq 0 ]; then
        echo "      Export-data complete."
        # A host without the game client exports successfully, but exports no icons,
        # and only the host's log says so. Say so here too. What counts as headless
        # is defined in export-host-lib.sh (docs/asset-export.md).
        local _export_host_dir=""
        if ! _export_host_dir=$(host_factorio_dir "$host_id" "$CONTROL_CONFIG"); then
          echo "      NOTE: could not ask $host_label for its Factorio directory, so it is not known whether icons were exported. Its log says so (docs/asset-export.md)."
        elif [ "$_export_host_dir" = "$HEADLESS_FACTORIO_DIR" ]; then
          echo "      NOTE: $host_label looks headless (its Factorio directory is $HEADLESS_FACTORIO_DIR, used when no game client is installed) — prototypes, locale and settings were exported, but no icons were (the host's log says why). Install the client on this host, then run this in the controller's Bash shell (docs/asset-export.md)"
          echo "        $_retry_cmd"
        fi
      else
        local _export_err="${CTL_ERR:-clusterioctl exited $_export_rc without a message}"
        # timeout's own statuses, as in seed_failed.
        if [ "$_export_rc" -eq 124 ] || [ "$_export_rc" -eq 137 ]; then
          _export_err="no answer within ${CTL_TRANSFER_TIMEOUT}s; the host may still be exporting"
        fi
        echo "      WARNING: export-data failed: $_export_err" >&2
        echo "        Check the log of $host_label, then run this in the controller's Bash shell (docs/asset-export.md)" >&2
        echo "        $_retry_cmd" >&2
      fi
      _EXPORT_DONE=true
    fi

    echo "      Starting instance: $instance_name"
    # Honest start (#20): the old single-shot `instance start || true` could
    # fire before the host had created the instance dir and swallowed the
    # failure — an instance silently stayed stopped. Retry until running,
    # WARN loud on giving up, with the last error the start command gave.
    # Each attempt and each status query is bounded by the lookup limit. Polled, because
    # clusterioctl can only ask for an instance's state, not wait for it.
    local _start_deadline=$((SECONDS + START_WAIT_SECONDS)) _started=false _start_err="" _err _list
    local _mods_missing=false
    while [ "$SECONDS" -lt "$_start_deadline" ]; do
      _err=$(timeout -k 5 "$CTL_LOOKUP_TIMEOUT" gosu clusterio npx clusterioctl --log-level error instance start "$instance_name" \
        --config "$CONTROL_CONFIG" 2>&1 >/dev/null) || true
      if [ -n "$_err" ]; then
        _start_err="$_err"
      fi
      # An instance whose mod pack lacks a mod a loaded plugin requires refuses to
      # start (Clusterio 2.1.1). That does not change by waiting.
      if [[ "$_err" == *"does not have the mods required by the loaded plugins"* ]]; then
        _mods_missing=true
        break
      fi
      sleep 5
      if _list=$(timeout -k 5 "$CTL_LOOKUP_TIMEOUT" gosu clusterio npx clusterioctl --log-level error instance list --output json \
            --config "$CONTROL_CONFIG" 2>/dev/null) \
         && [ "$(node "$SCRIPT_LIB_DIR/ctl-json.cjs" instance "$instance_name" status <<<"$_list" 2>/dev/null)" = "running" ]; then
        _started=true
        break
      fi
    done
    if [ "$_started" = "true" ]; then
      echo "      Instance '$instance_name' is running."
    elif [ "$_mods_missing" = "true" ]; then
      echo "      WARNING: instance '$instance_name' cannot start: its mod pack lacks mods a loaded plugin requires (retrying cannot help)" >&2
      sed 's/^/        /' <<<"$_start_err" >&2
    else
      echo "      WARNING: instance '$instance_name' did not reach running within ${START_WAIT_SECONDS}s — check the host's logs" >&2
      if [ -n "$_start_err" ]; then
        sed 's/^/        /' <<<"$_start_err" >&2
      fi
    fi
  else
    echo "      Skipping auto-start (instance.auto_start=false)"
  fi
  # Only now: a run that is stopped during the export or the start does both again. A start that
  # failed is reported above and not repeated, because the instance is complete.
  end_unfinished "$instance_name"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
wait_for_hosts "$HOST_COUNT"

# Track whether export-data has been run (only once, on the designated EXPORT_HOST)
_EXPORT_DONE=false

echo "Processing seed data..."
for host_dir in "$SEED_DATA_DIR/hosts"/*/; do
  if [ ! -d "$host_dir" ]; then
    continue
  fi

  host_name=$(basename "$host_dir")
  # The host number from the folder name (e.g., clusterio-host-1 -> 1), read as decimal like
  # configure-host.cjs does (clusterio-host-08 -> 8). Empty for a host with a name of its own.
  host_number=$(grep -oE '[0-9]+$' <<<"$host_name" | sed -E 's/^0+([0-9])/\1/' || true)

  resolve_rc=0
  host_id=$(resolve_host_id "$host_name" "$host_number") || resolve_rc=$?
  if [ "$resolve_rc" -ne 0 ]; then
    if [ "$resolve_rc" -eq 2 ]; then
      echo "  ERROR: could not list the controller's hosts, so seed folder '$host_name' has no host to go to. Skipping its instances." >&2
    else
      echo "  ERROR: no registered host matches seed folder '$host_name' — the folder has the name of its host. The controller sets up clusterio-host-1 to clusterio-host-HOST_COUNT (now $HOST_COUNT). Skipping its instances." >&2
    fi
    SEED_FAILURES=$((SEED_FAILURES + 1))
    continue
  fi

  echo "  Processing host: $host_name (id $host_id)"

  for instance_dir in "$host_dir"*/; do
    if [ -d "$instance_dir" ]; then
      # Tolerated on purpose, and only because seed_instance has already logged
      # the reason and incremented SEED_FAILURES: one broken instance must not
      # strand the rest of the cluster. The non-zero exit below is what carries
      # the failure to the caller.
      seed_instance "$instance_dir" "$host_id" "$host_number" "$host_name" || true
    fi
  done
done

if [ "$SEED_FAILURES" -gt 0 ] && [ "$SEED_DEFERRALS" -eq "$SEED_FAILURES" ]; then
  echo "Instance seeding is not finished: $SEED_DEFERRALS instance(s) wait for a host that is not connected." >&2
  exit 75
elif [ "$SEED_FAILURES" -gt 0 ]; then
  echo "Instance seeding finished with $SEED_FAILURES failure(s) — see the ERROR lines above." >&2
  exit 1
fi

echo "Instance seeding complete."
