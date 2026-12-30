#!/bin/bash
# seed-controller-config.sh
# Applies seeded controller and plugin settings from:
#   <seed-controller-dir>/config.json
#   <seed-controller-dir>/plugins/*.json   (sorted; *.example.json skipped)
#
# Runs before `clusteriocontroller run`, after external and npm plugins are installed,
# so Clusterio validates every plugin field against its real config schema.
# Never logs setting values so ${ENV_VAR} tokens cannot leak into container logs.
set -eo pipefail

SEED_CONTROLLER_DIR="$1"
CONFIG_TARGET="$2"
CONTROLLER_BIN="${CLUSTERIO_CONTROLLER_BIN:-/clusterio/node_modules/.bin/clusteriocontroller}"
CONFIG_PARSER="${CONTROLLER_CONFIG_PARSER:-/scripts/controller-config.cjs}"

if [ -z "$SEED_CONTROLLER_DIR" ] || [ -z "$CONFIG_TARGET" ]; then
  echo "Usage: seed-controller-config.sh SEED_CONTROLLER_DIR CONFIG_TARGET" >&2
  exit 1
fi

if [ ! -d "$SEED_CONTROLLER_DIR" ]; then
  exit 0
fi

# Capture parser output to a temp file so parser failures (invalid JSON, missing
# ${ENV_VAR}, bad field name) abort cleanly under `set -e`.
TMP_PAIRS=$(mktemp)
trap 'rm -f "$TMP_PAIRS"' EXIT

if ! node "$CONFIG_PARSER" settings "$SEED_CONTROLLER_DIR" > "$TMP_PAIRS"; then
  echo "ERROR: could not read seeded controller/plugin config from $SEED_CONTROLLER_DIR" >&2
  exit 1
fi

if [ ! -s "$TMP_PAIRS" ]; then
  exit 0
fi

echo "Applying seeded controller & plugin settings from $SEED_CONTROLLER_DIR..."
COUNT=0
while IFS= read -r -d '' field && IFS= read -r -d '' value; do
  echo "  Setting config: $field"
  # Clusterio 2.1.2 can log a validation error and still exit zero. At
  # --log-level error a successful set is silent. Never forward diagnostics
  # from a plugin validator, which can include the expanded value.
  if ! diagnostic=$(gosu clusterio "$CONTROLLER_BIN" --log-level error config set "$field" "$value" --config "$CONFIG_TARGET" 2>&1) \
      || [ -n "$diagnostic" ]; then
    echo "ERROR: Clusterio rejected seeded config field '$field' (check plugin installation and field schema)" >&2
    exit 1
  fi
  COUNT=$((COUNT + 1))
done < "$TMP_PAIRS"

echo "Applied $COUNT seeded controller/plugin setting(s)."
