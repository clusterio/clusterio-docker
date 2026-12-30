#!/bin/bash
# controller-entrypoint.sh
set -eo pipefail

DATA_DIR="/clusterio/data"
CONFIG_PATH="$DATA_DIR/config-controller.json"
TOKENS_DIR="/clusterio/tokens"
# Cluster-ADMIN ctl config shared with the hosts. The filename is this
# image's token-exchange contract; the configuration keys use ctl.*.
CONTROL_CONFIG="$TOKENS_DIR/config-control.json"
EXTERNAL_PLUGINS_DIR="/clusterio/external_plugins"
SEED_DATA_DIR="/clusterio/seed-data"
# Number of hosts named clusterio-host-1..N that get a token on the shared volume and that
# seeding waits for. 0 for a controller whose hosts are approved by hand.
HOST_COUNT=${HOST_COUNT:-0}

# Create data directory and fix permissions
mkdir -p "$DATA_DIR" "$TOKENS_DIR"
chown -R clusterio:clusterio "$DATA_DIR" "$TOKENS_DIR"

# Clean up stale lock files from an unclean shutdown (e.g. docker restart).
# Assumes a single controller per data volume (the supported topology); only
# removes (and logs) when a lock is actually present. Clusterio's own lock files
# (#815) are what guard against two controllers concurrently sharing a volume.
if compgen -G "$DATA_DIR/*.lock" > /dev/null 2>&1; then
  echo "Removing stale controller lock file(s) from a previous run"
  rm -f "$DATA_DIR"/*.lock
fi

# Honest readiness: the healthcheck requires this marker, written once hosts can use the
# controller (mark_ready below) — clear any stale copy first.
rm -f "$DATA_DIR/.seed-healthy"

source /scripts/check-storage.sh
check_storage /clusterio/static

# Mirror Clusterio's on-disk cluster log to stdout (CLUSTERIO_LOG_TO_STDOUT).
source /scripts/stream-logs.sh
start_log_streamer /clusterio/logs/cluster cluster

# Handle external plugins if mounted
source /scripts/install-plugins.sh
install_external_plugins "$EXTERNAL_PLUGINS_DIR"

# Plugins published on npm, named in CLUSTERIO_NPM_PLUGINS. Before the first Clusterio command,
# so the plugins' config fields exist.
install_npm_plugins

# First run: no config file yet. The file is written under another name and gets its real one
# as the last step, so a setup that fails or is stopped halfway is done again from the start.
#
# Images up to 2.1.2.r6 wrote it first. There, a setup that failed left the config file but no
# admin login, and the controller could never start. Such a volume has neither the admin login
# (written by the setup) nor the seeding marker (written after the first good start). With users
# and without a name for the admin there is nothing to repair with, but the controller can run.
FIRST_RUN=false
SETUP_CONFIG="$CONFIG_PATH.setup"
# A repair that was stopped itself leaves the file under its other name.
if [ -f "$CONFIG_PATH" ] \
   && { [ -f "$SETUP_CONFIG" ] || { [ ! -f "$CONTROL_CONFIG" ] && [ ! -f "$DATA_DIR/.seed-complete" ]; }; } \
   && { [ -n "$INIT_CLUSTERIO_ADMIN" ] || [ ! -s "$DATA_DIR/database/users.json" ]; }; then
  echo "The first setup of this controller was not finished. Doing it again..."
  FIRST_RUN=true
elif [ ! -f "$CONFIG_PATH" ]; then
  echo "First run detected, configuring controller..."
  FIRST_RUN=true
fi
if [ "$FIRST_RUN" = true ]; then
  # Before anything is written: this is the step that is easy to forget.
  if [ -z "$INIT_CLUSTERIO_ADMIN" ]; then
    echo "ERROR: INIT_CLUSTERIO_ADMIN is not set, so there is no name for the admin user. Set it in .env (or in the container's environment) and recreate the container: docker compose up -d" >&2
    exit 1
  fi
  rm -f "$SETUP_CONFIG"
  if [ -f "$CONFIG_PATH" ]; then
    # Keeps what is set there. The original stays until the setup is complete.
    cp -p "$CONFIG_PATH" "$SETUP_CONFIG"
  fi

  # Seed database files from seed-data/controller/database/ BEFORE any config. With a config
  # file, the controller may have run already, and then its database is newer than the seed.
  # Without one the files there are from an attempt at this setup, so a corrected seed file
  # has to replace them.
  if [ -d "$SEED_DATA_DIR/controller/database" ]; then
    echo "Seeding database files..."
    mkdir -p "$DATA_DIR/database"
    for db_file in "$SEED_DATA_DIR/controller/database"/*.json; do
      if [ -f "$db_file" ]; then
        filename=$(basename "$db_file")
        # Skip example files
        if [[ "$filename" != *.example.json ]] && { [ ! -f "$CONFIG_PATH" ] || [ ! -e "$DATA_DIR/database/$filename" ]; }; then
          echo "  Copying: $filename"
          cp "$db_file" "$DATA_DIR/database/$filename.tmp"
          mv "$DATA_DIR/database/$filename.tmp" "$DATA_DIR/database/$filename"
        fi
      fi
    done
    chown -R clusterio:clusterio "$DATA_DIR/database"
  fi

  # Clusterio 2.0: config files are created explicitly. `config set` against a
  # missing file now fails ("Failed to load") instead of initialising it, and
  # `config create` is a no-op once the file exists.
  gosu clusterio npx clusteriocontroller --log-level error config create --config "$SETUP_CONFIG"

  # Configure paths relative to data volume
  gosu clusterio npx clusteriocontroller --log-level error config set controller.database_directory "$DATA_DIR/database" --config "$SETUP_CONFIG"
  gosu clusterio npx clusteriocontroller --log-level error config set controller.http_port "${CONTROLLER_HTTP_PORT:-8080}" --config "$SETUP_CONFIG"
  if [ -n "$CONTROLLER_PUBLIC_ADDRESS" ]; then
    # The field is controller.public_url; controller.public_address never existed,
    # so this line used to abort the first run (set -e) whenever the variable was set.
    gosu clusterio npx clusteriocontroller --log-level error config set controller.public_url "$CONTROLLER_PUBLIC_ADDRESS" --config "$SETUP_CONFIG"
  fi
  if [ -n "$FACTORIO_USERNAME" ]; then
    gosu clusterio npx clusteriocontroller --log-level error config set controller.factorio_username "$FACTORIO_USERNAME" --config "$SETUP_CONFIG"
  fi
  if [ -n "$FACTORIO_TOKEN" ]; then
    gosu clusterio npx clusteriocontroller --log-level error config set controller.factorio_token "$FACTORIO_TOKEN" --config "$SETUP_CONFIG"
  fi

  # Seed controller and plugin settings (seed-data/controller/config.json and
  # seed-data/controller/plugins/*.json) before bootstrap/startup so plugins
  # receive their initial config on the very first boot.
  /scripts/seed-controller-config.sh "$SEED_DATA_DIR/controller" "$SETUP_CONFIG"

  # --- Bootstrap (must run BEFORE controller starts) ---
  # These commands modify database files on disk. The controller loads them
  # into memory at startup, so they must be written before `controller run`.

  # Only create admin if not already present in seeded database
  if [ -f "$DATA_DIR/database/users.json" ] && grep -q "\"name\":.*\"$INIT_CLUSTERIO_ADMIN\"" "$DATA_DIR/database/users.json"; then
    echo "Admin user '$INIT_CLUSTERIO_ADMIN' found in seeded database — skipping bootstrap create-admin"
  else
    echo "Creating admin user: $INIT_CLUSTERIO_ADMIN"
    gosu clusterio npx clusteriocontroller --log-level error bootstrap create-admin "$INIT_CLUSTERIO_ADMIN" --config "$SETUP_CONFIG"
  fi

  # Generate control config (token) for API access. The filename stays config-control.json
  # even though Clusterio 2.0's default became config-ctl.json (hosts, CI and tooling read
  # it); only the keys inside follow upstream (ctl.*). Clusterio writes it 0600 as
  # clusterio (gosu) — the ownership matters: hosts read it over the shared volume as the
  # same uid.
  echo "Generating control config for API access..."
  gosu clusterio npx clusteriocontroller --log-level error bootstrap create-ctl-config "$INIT_CLUSTERIO_ADMIN" --output "$CONTROL_CONFIG" --config "$SETUP_CONFIG"
  if [ ! -s "$CONTROL_CONFIG" ]; then
    echo "ERROR: create-ctl-config did not produce $CONTROL_CONFIG — cannot provision API token" >&2
    exit 1
  fi
  # create-ctl-config bakes ctl.controller_url from controller.public_url, which this
  # container may not be able to reach (reverse proxy, no hairpin NAT) — and clusterioctl
  # hangs on an unreachable controller instead of failing. Everything in this container
  # dials loopback; the host's connection check derives its own copy from CONTROLLER_URL.
  # This call edits the file and contacts no controller, so it needs no time limit.
  gosu clusterio npx clusterioctl --log-level error config set ctl.controller_url "http://localhost:${CONTROLLER_HTTP_PORT:-8080}/" --config "$CONTROL_CONFIG"
  chown clusterio:clusterio "$CONTROL_CONFIG"
  chmod 600 "$CONTROL_CONFIG"

  # The setup is complete: from here on this is not a first run any more.
  mv "$SETUP_CONFIG" "$CONFIG_PATH"
elif [ "${CLUSTERIO_RESEED_CONTROLLER_CONFIG:-false}" = "true" ]; then
  # Opt-in re-application of seeded controller/plugin settings on existing volumes
  # (useful for repeatable automated tests without wiping saves, users, or tokens).
  /scripts/seed-controller-config.sh "$SEED_DATA_DIR/controller" "$CONFIG_PATH"
fi

# Log retention is applied at startup and hourly. Verify the setting before starting
# the controller, since continuing with a rejected value could delete logs.
if [ -n "${CLUSTERIO_LOG_RETENTION_DAYS:-}" ]; then
  if ! [[ "$CLUSTERIO_LOG_RETENTION_DAYS" =~ ^[0-9]{1,5}$ ]]; then
    echo "ERROR: CLUSTERIO_LOG_RETENTION_DAYS must be a whole number of days (0 keeps logs forever), got '$CLUSTERIO_LOG_RETENTION_DAYS'" >&2
    exit 1
  fi
  gosu clusterio npx clusteriocontroller --log-level error config set controller.log_retention_days "$CLUSTERIO_LOG_RETENTION_DAYS" --config "$CONFIG_PATH"
  APPLIED_RETENTION=$(gosu clusterio npx clusteriocontroller --log-level error config show controller.log_retention_days --config "$CONFIG_PATH")
  if [ "$APPLIED_RETENTION" != "$((10#$CLUSTERIO_LOG_RETENTION_DAYS))" ]; then
    echo "ERROR: could not set controller.log_retention_days to $CLUSTERIO_LOG_RETENTION_DAYS (it reads back as '$APPLIED_RETENTION')" >&2
    exit 1
  fi
fi

# Static-cache patch (absorbed consumer fix): the controller serves /static with
# immutable 1y headers, pinning stale web-UI chunks on returning browsers after
# upgrades. Flip to revalidation unless the consumer explicitly opts out.
if [ "${CONTROLLER_STATIC_CACHE_MODE:-revalidate}" != "immutable" ]; then
  node /scripts/patches/disable-immutable-cache.js
fi

# Opt-in dev web-manifest reload: refreshes each plugin's dist/web/manifest.json
# on /api/plugins so bind-mounted plugin UI rebuilds take effect on browser refresh
# without restarting the controller. Safe no-op once upstream core supports this.
if [ "${CLUSTERIO_DEV_WEB_RELOAD:-false}" = "true" ]; then
  node /scripts/patches/dev-web-manifest-reload.js
fi

/scripts/run-pre-start.sh controller "$CONFIG_PATH"

# Start controller in background. Run the bin directly, not via npx: npm exec does not
# forward SIGTERM, so the controller would be killed without saving its data.
# When CLUSTERIO_CAN_RESTART=true (used with Docker restart policies), Clusterio enables
# its built-in controller restart API/UI button and exits non-zero on restart so Docker
# brings it right back up.
CONTROLLER_RUN_ARGS=(run --config "$CONFIG_PATH")
if [ "${CLUSTERIO_CAN_RESTART:-false}" = "true" ]; then
  CONTROLLER_RUN_ARGS+=(--can-restart)
fi
gosu clusterio /clusterio/node_modules/.bin/clusteriocontroller "${CONTROLLER_RUN_ARGS[@]}" &
CONTROLLER_PID=$!

# Forward signals to the controller process for graceful shutdown
trap '[ -z "$SEED_RETRY_PID" ] || kill "$SEED_RETRY_PID" 2>/dev/null || true; kill $CONTROLLER_PID; wait $CONTROLLER_PID; exit $?' SIGTERM SIGINT

# Wait for controller to be ready. A controller that stops first (a plugin that throws while
# loading, a config it cannot read) will never answer: exit with its status, so the container
# stops and a restart policy applies, instead of waiting here forever.
echo "Waiting for controller to start..."
until curl -sf http://localhost:${CONTROLLER_HTTP_PORT:-8080}/ > /dev/null 2>&1; do
    if ! kill -0 "$CONTROLLER_PID" 2>/dev/null; then
        status=0; wait "$CONTROLLER_PID" || status=$?
        echo "ERROR: the controller stopped before it answered HTTP (exit status $status) — its output is above" >&2
        [ "$status" -ne 0 ] || status=1
        exit "$status"
    fi
    sleep 2
done
echo "Controller is ready"

# Host tokens (Clusterio 2.1). The controller no longer signs a token for a host that does
# not exist yet, so each expected host is created through the running controller's host
# pairing endpoint and its token written to the shared volume. Every start, gaps only:
# raising HOST_COUNT issues the new host's token on the next start, and a token the
# controller still accepts is never replaced. Hosts wait for their file.
# Not fatal: a failure here leaves the affected hosts waiting, not the controller dead.
if [ ! -f "$CONTROL_CONFIG" ]; then
  # The setup wrote it, and nothing writes it again. Everything below needs it.
  echo "ERROR: the admin login $CONTROL_CONFIG is missing (was the tokens volume deleted?). Without it no host gets a token, and mods and instances are not seeded. docs/consumer-integration.md, \"When the tokens volume is lost\", says how to write it again." >&2
elif [ "$HOST_COUNT" -gt 0 ]; then
  echo "Checking tokens for $HOST_COUNT host(s)..."
  gosu clusterio node /scripts/provision-hosts.cjs "$CONTROL_CONFIG" "$TOKENS_DIR" "$HOST_COUNT" \
    || echo "ERROR: not every host has a token — the hosts named above cannot join until the next controller start succeeds in issuing one" >&2
fi

# On first run, seed data via API (requires running controller)
# Also re-attempt if a previous first run was interrupted (marker not written)
SEED_MARKER="$DATA_DIR/.seed-complete"
mark_seeded() { touch "$SEED_MARKER"; chown clusterio:clusterio "$SEED_MARKER"; echo "Seeding complete."; }

NEEDS_SEEDING=false
if [ "$FIRST_RUN" = true ] || [ ! -f "$SEED_MARKER" ]; then NEEDS_SEEDING=true; fi

# Healthy means: configured, host tokens issued, default mod pack and seed mods in place. It
# does not wait for the seeded instances. They need connected hosts, and a compose file that
# starts its hosts once the controller is healthy would have both sides wait for each other.
mark_ready() { touch "$DATA_DIR/.seed-healthy"; echo "Controller is ready for its hosts — its healthcheck can now pass"; }

# Default mod pack (used by both first-run seeding and ongoing mod uploads). It is created
# only while the cluster is being set up.
DEFAULT_MOD_PACK="${DEFAULT_MOD_PACK:-Base Game 2.1}"
DEFAULT_FACTORIO_VERSION="${DEFAULT_FACTORIO_VERSION:-2.1}"
source /scripts/factorio-track.sh
source /scripts/default-mod-pack.sh
MOD_PACK_READY=true
resolve_default_mod_pack "$NEEDS_SEEDING" || MOD_PACK_READY=false
if [ "$NEEDS_SEEDING" = true ] && [ "$MOD_PACK_READY" = true ]; then
  set_default_mod_pack || MOD_PACK_READY=false
fi

if [ "$NEEDS_SEEDING" = true ] && [ "$MOD_PACK_READY" != true ]; then
  # The controller stays up, so that the cluster can be used and repaired. Instances wait:
  # they would run with another mod pack, and a later start would not touch them again.
  echo "ERROR: the default mod pack is not ready (reason above), so no instances are created in this start and $SEED_MARKER is not written. Correct the reason and recreate the controller (docker compose up -d), or restart it: seeding then runs again." >&2
  /scripts/seed-mods.sh "$CONTROL_CONFIG" "$MOD_PACK_ID" || true
  mark_ready
elif [ "$NEEDS_SEEDING" = true ]; then
  # Seed mods before instances: Factorio removes from a save what belongs to a mod that is not
  # there, so a seeded world must not run before all of them are.
  SEED_RC=0
  if /scripts/seed-mods.sh "$CONTROL_CONFIG" "$MOD_PACK_ID"; then
    mark_ready
    # Seed instances from seed-data/hosts/. A non-zero exit means at least one
    # instance failed; the script has already logged which and why.
    /scripts/seed-instances.sh "$CONTROL_CONFIG" "$HOST_COUNT" || SEED_RC=$?
  else
    echo "ERROR: not all seed mods are in place, so no instances are created in this start. Correct or remove the mods named above and restart the controller." >&2
    mark_ready
    SEED_RC=1
  fi
  if [ "$SEED_RC" -eq 75 ] && ! [[ "${SEED_RETRY_WAIT_SECONDS:=1800}" =~ ^[0-9]{1,7}$ ]]; then
    echo "ERROR: SEED_RETRY_WAIT_SECONDS must be a whole number of seconds (0 turns the retry off), got '$SEED_RETRY_WAIT_SECONDS' — seeding is not retried in the background" >&2
    SEED_RC=1
  fi

  if [ "$SEED_RC" -eq 0 ]; then
    # Mark seeding as complete so restarts don't re-seed
    mark_seeded
  elif [ "$SEED_RC" -eq 75 ] && [ "$((10#$SEED_RETRY_WAIT_SECONDS))" -gt 0 ]; then
    # Exit 75: the only failures are instances whose host is not connected. A second pass in
    # the background waits for the hosts, and the trap stops it.
    echo "Seeding continues in the background: waiting up to $((10#$SEED_RETRY_WAIT_SECONDS))s for the hosts that are not connected yet."
    (
      HOST_WAIT_SECONDS=$((10#$SEED_RETRY_WAIT_SECONDS)) HOST_POLL_SECONDS=10 /scripts/seed-instances.sh "$CONTROL_CONFIG" "$HOST_COUNT" &
      trap 'kill "$!" 2>/dev/null; exit 143' TERM
      if wait "$!"; then
        mark_seeded
      else
        echo "WARNING: background instance seeding reported failures — NOT writing $SEED_MARKER, so the next start will retry. Review the lines above." >&2
      fi
    ) &
    SEED_RETRY_PID=$!
  else
    # Deliberately NOT fatal, and deliberately still "healthy". Aborting
    # here would exit the entrypoint and restart-loop the container on a
    # permanently bad instance.json, and marking the controller unhealthy would
    # block hosts (they gate on controller health) — turning a partial seeding
    # failure into a dead cluster. Instead: stay up, be loud, and withhold the
    # marker so the next start continues with what is unfinished. It skips an
    # existing instance that has a host and is finished; one without a host that seeding did
    # not begin is a failure until it has one.
    echo "WARNING: instance seeding reported failures — NOT writing $SEED_MARKER, so the next start will retry. Review the ERROR and WARNING lines above." >&2
  fi
else
  # Not first run — upload the seed mods again, which picks up any added since the last run.
  # A failure is reported there and tried again by the next start.
  /scripts/seed-mods.sh "$CONTROL_CONFIG" "$MOD_PACK_ID" || true
  mark_ready
fi

# Keep controller running
wait $CONTROLLER_PID
