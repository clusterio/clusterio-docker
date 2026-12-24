#!/bin/bash
# seed-mods.sh
# Uploads Factorio mod .zip files from seed-data/mods/ to the controller,
# then adds them to the default mod pack so instances actually load them.
#
# Clusterio mod flow:  Controller → Host (cached on demand) → Instance (symlinked)
# Runs on every controller startup (not just first run) so that new mods added
# to seed-data/mods/ are picked up without requiring a full volume wipe.
# Every mod is uploaded again on every start: Clusterio replaces a file it already has.
# Adding a mod that is already in the pack sets its version.
#
# Expected arguments:
#   $1 = CONTROL_CONFIG   (path to config-control.json)
#   $2 = MOD_PACK_ID      (optional — default mod pack ID to add mods to)
#
# Reads from: /clusterio/seed-data/mods/*.zip
# Exit status: 1 when a mod was not uploaded or is in no mod pack because of its file name, or
# when the mod pack could not be changed, else 0.

set -eo pipefail

CONTROL_CONFIG="$1"
MOD_PACK_ID="$2"
SEED_MODS_DIR="/clusterio/seed-data/mods"
# Time limits, in seconds, for clusterioctl calls: it has no client-side timeout and waits
# forever on a controller that does not answer (see seed-instances.sh).
CTL_ACTION_TIMEOUT="${CTL_ACTION_TIMEOUT:-60}"
CTL_TRANSFER_TIMEOUT="${CTL_TRANSFER_TIMEOUT:-300}"
# A brief failure must not hold up the setup of a whole cluster, so an upload is tried again.
UPLOAD_TRIES=3
UPLOAD_PAUSE=5

if [ ! -d "$SEED_MODS_DIR" ]; then
  exit 0
fi

# Collect mod zips (ignore .gitkeep and non-zip files)
shopt -s nullglob
MOD_FILES=("$SEED_MODS_DIR"/*.zip)
shopt -u nullglob

if [ ${#MOD_FILES[@]} -eq 0 ]; then
  exit 0
fi

echo "Seeding ${#MOD_FILES[@]} mod(s) to controller..."

# mod_ctl <seconds> <clusterioctl arguments...>
# Leaves the reason in REASON when the call fails.
mod_ctl() {
  local limit="$1" rc=0; shift
  REASON=$(timeout -k 5 "$limit" gosu clusterio npx clusterioctl --log-level error "$@" \
    --config "$CONTROL_CONFIG" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    # timeout's own statuses: stopped at the limit (124), or killed after ignoring that (137).
    REASON="no answer within ${limit}s"
  elif [ "$rc" -ne 0 ] && [ -z "$REASON" ]; then
    REASON="clusterioctl exited $rc without a message"
  fi
  return "$rc"
}

# Track mods to add to the mod pack
MOD_NAMES=()
declare -A MOD_VERSIONS=() FAILED_MODS=()

# upload_mod <file>: returns 1, with REASON, when no try worked.
upload_mod() {
  local try rc
  for ((try = 1; ; try++)); do
    rc=0
    mod_ctl "$CTL_TRANSFER_TIMEOUT" mod upload "$1" || rc=$?
    [ "$rc" -ne 0 ] || return 0
    if [ "$try" -ge "$UPLOAD_TRIES" ]; then
      # Without an answer to any try the controller is stuck: the other mods get one try each,
      # or the start would wait for hours.
      if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then UPLOAD_TRIES=1; fi
      return 1
    fi
    echo "    Upload failed ($REASON), trying again in ${UPLOAD_PAUSE}s..."
    sleep "$UPLOAD_PAUSE"
  done
}
FAILED_UPLOADS=0
BAD_NAMES=0

for mod_file in "${MOD_FILES[@]}"; do
  mod_filename=$(basename "$mod_file" .zip)
  echo "  Uploading: ${mod_filename}.zip"
  uploaded=true
  if ! upload_mod "$mod_file"; then
    uploaded=false
    FAILED_UPLOADS=$((FAILED_UPLOADS + 1))
    echo "    ERROR: could not upload ${mod_filename}.zip: $REASON" >&2
  fi

  # Parse mod name and version from filename (Factorio convention: name_version.zip)
  # The last _N.N.N segment is the version; everything before is the mod name.
  if [[ "$mod_filename" =~ ^(.+)_([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    mod_name="${BASH_REMATCH[1]}"
    mod_version="${BASH_REMATCH[2]}"
    [ "$uploaded" = true ] || FAILED_MODS["$mod_name"]="$mod_version"
    previous_version="${MOD_VERSIONS[$mod_name]-}"
    if [ -z "$previous_version" ]; then
      MOD_NAMES+=("$mod_name")
      MOD_VERSIONS["$mod_name"]="$mod_version"
    else
      MOD_VERSIONS["$mod_name"]=$(printf '%s\n' "$previous_version" "$mod_version" | LC_ALL=C sort -V | tail -n 1)
    fi
  else
    BAD_NAMES=$((BAD_NAMES + 1))
    echo "    ERROR: $mod_filename.zip is not named like name_1.2.3.zip, so it was added to no mod pack. Rename or remove it." >&2
  fi
done

# An instance starts only if the controller has every mod of its pack, so a mod that did not
# arrive stays out. That goes for all versions of it: the versions that did arrive could be
# older than the one already in the pack.
MODS_TO_ADD=()
for mod_name in "${MOD_NAMES[@]}"; do
  if [ -n "${FAILED_MODS[$mod_name]-}" ]; then
    echo "  WARNING: mod pack entry of '$mod_name' left as it is, because ${mod_name}_${FAILED_MODS[$mod_name]}.zip was not uploaded" >&2
  else
    MODS_TO_ADD+=("$mod_name:${MOD_VERSIONS[$mod_name]}")
  fi
done

if [ ${#MODS_TO_ADD[@]} -gt 0 ] && [ -z "$MOD_PACK_ID" ]; then
  echo "  WARNING: uploaded, but added to no mod pack, because the default mod pack was not found: ${MODS_TO_ADD[*]}. Add them to a mod pack in the web UI, or set DEFAULT_MOD_PACK to one that exists." >&2
elif [ ${#MODS_TO_ADD[@]} -gt 0 ]; then
  echo "Adding ${#MODS_TO_ADD[@]} mod(s) to mod pack $MOD_PACK_ID..."
  if mod_ctl "$CTL_ACTION_TIMEOUT" mod-pack edit "$MOD_PACK_ID" --add-mods "${MODS_TO_ADD[@]}"; then
    echo "  Mods added: ${MODS_TO_ADD[*]}"
  else
    echo "  ERROR: could not add mods to mod pack $MOD_PACK_ID: $REASON" >&2
    PACK_FAILED=true
  fi
fi

if [ "$FAILED_UPLOADS" -gt 0 ]; then
  echo "Mod seeding finished; $FAILED_UPLOADS file(s) were not uploaded, see the errors above. The next start tries again." >&2
fi
if [ "$FAILED_UPLOADS" -gt 0 ] || [ "$BAD_NAMES" -gt 0 ] || [ "${PACK_FAILED:-false}" = true ]; then
  exit 1
else
  echo "Mod seeding complete."
fi
