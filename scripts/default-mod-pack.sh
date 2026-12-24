#!/bin/bash
# default-mod-pack.sh — sourced by controller-entrypoint.sh.
#
# Finds, creates and sets the controller's default mod pack. Reads CONTROL_CONFIG,
# DEFAULT_MOD_PACK and DEFAULT_FACTORIO_VERSION. Both functions print the reason when they
# fail and return 1; the caller decides what a failure means for the start.

# Time limit, in seconds, for the clusterioctl calls: clusterioctl has no client-side timeout
# and waits forever on a controller that does not answer (see seed-instances.sh). The lookup
# gets the same limit as the changes: a pack is created only on its answer.
CTL_ACTION_TIMEOUT="${CTL_ACTION_TIMEOUT:-60}"
MOD_PACK_ID=""
# Holds the name of a pack from before it is created until its DLC mods are enabled.
MOD_PACK_BEGUN="${MOD_PACK_BEGUN:-/clusterio/data/.mod-pack-begun}"

# mod_pack_ctl <clusterioctl arguments...>
# Leaves the output in CTL_OUT and, when the call fails, the reason in CTL_REASON.
mod_pack_ctl() {
  local rc=0 err
  err=$(mktemp)
  CTL_REASON=""
  CTL_OUT=$(timeout -k 5 "$CTL_ACTION_TIMEOUT" gosu clusterio npx clusterioctl --log-level error "$@" \
    --config "$CONTROL_CONFIG" 2>"$err") || rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    # timeout's own statuses: stopped at the limit (124), or killed after ignoring that (137).
    CTL_REASON="no answer within ${CTL_ACTION_TIMEOUT}s"
  elif [ "$rc" -ne 0 ]; then
    # With --output json, clusterioctl prints its error as JSON on standard output.
    CTL_REASON=$(node /scripts/ctl-json.cjs field message <<<"$CTL_OUT" 2>/dev/null) || CTL_REASON=$(cat "$err")
    CTL_REASON="${CTL_REASON:-clusterioctl exited $rc without a message}"
  fi
  rm -f "$err"
  return "$rc"
}

# resolve_default_mod_pack <true|false: may it be created?>
# Sets MOD_PACK_ID to the id of the pack named DEFAULT_MOD_PACK. When there is none it is
# created if that is allowed; otherwise MOD_PACK_ID stays empty, which is not a failure.
resolve_default_mod_pack() {
  local may_create="$1" lookup_rc=0
  MOD_PACK_ID=""
  if ! mod_pack_ctl mod-pack list --output json; then
    echo "ERROR: could not ask the controller for its mod packs: $CTL_REASON" >&2
    return 1
  fi
  # 1 means that no pack has this name. Anything else is not an answer: the controller
  # accepts a second pack of the same name, so none is created then.
  MOD_PACK_ID=$(node /scripts/ctl-json.cjs mod-pack-id "$DEFAULT_MOD_PACK" <<<"$CTL_OUT") || lookup_rc=$?
  if [ "$lookup_rc" -gt 1 ]; then
    echo "ERROR: could not read the controller's list of mod packs" >&2
    return 1
  fi
  if [ "$lookup_rc" -eq 0 ]; then
    # Created by an earlier start that got no answer or was stopped before the DLC mods.
    if [ "$(cat "$MOD_PACK_BEGUN" 2>/dev/null)" = "$DEFAULT_MOD_PACK" ]; then enable_dlc_mods || return 1; fi
    return 0
  elif [ "$may_create" != true ]; then
    return 0
  fi

  echo "Mod pack '$DEFAULT_MOD_PACK' not found — creating it (Factorio $DEFAULT_FACTORIO_VERSION)..."
  echo "$DEFAULT_MOD_PACK" | gosu clusterio tee "$MOD_PACK_BEGUN" >/dev/null
  # Answers {"id":…,"name":…}.
  if ! mod_pack_ctl mod-pack create "$DEFAULT_MOD_PACK" "$DEFAULT_FACTORIO_VERSION" --output json; then
    echo "ERROR: could not create mod pack '$DEFAULT_MOD_PACK' for Factorio '$DEFAULT_FACTORIO_VERSION' (DEFAULT_MOD_PACK, DEFAULT_FACTORIO_VERSION): $CTL_REASON" >&2
    return 1
  fi
  if ! MOD_PACK_ID=$(node /scripts/ctl-json.cjs field id <<<"$CTL_OUT"); then
    MOD_PACK_ID=""
    echo "ERROR: created mod pack '$DEFAULT_MOD_PACK', but could not read its id" >&2
    return 1
  fi
  echo "  Created mod pack '$DEFAULT_MOD_PACK' (ID: $MOD_PACK_ID)"
  enable_dlc_mods
}

enable_dlc_mods() {
  # Enable DLC mods if the pack name contains "Space Age" (Clusterio creates
  # builtin DLC mods as disabled by default — this enables them explicitly).
  # Factorio 2.1 has a fourth one, recycler, which space-age and quality need there;
  # Clusterio refuses the whole change when a mod is unknown to the pack's version.
  local mods=(space-age elevated-rails quality)
  if [ "$(printf '%s\n' 2.1 "$DEFAULT_FACTORIO_VERSION" | sort -V | head -n 1)" = 2.1 ]; then mods+=(recycler); fi
  if grep -qi "space.age" <<<"$DEFAULT_MOD_PACK"; then
    echo "  Enabling DLC mods (${mods[*]})..."
    # A failure, because a Space Age save would lose what belongs to them. The note stays, so
    # the next start tries again.
    if ! mod_pack_ctl mod-pack edit "$MOD_PACK_ID" --enable-mods "${mods[@]}"; then
      echo "ERROR: could not enable the DLC mods of mod pack '$DEFAULT_MOD_PACK': $CTL_REASON" >&2
      return 1
    fi
  fi
  gosu clusterio rm -f "$MOD_PACK_BEGUN"
}

# Makes MOD_PACK_ID the pack that instances without one of their own use.
set_default_mod_pack() {
  echo "Setting default mod pack: $DEFAULT_MOD_PACK"
  if ! mod_pack_ctl controller config set controller.default_mod_pack_id "$MOD_PACK_ID"; then
    echo "ERROR: could not make '$DEFAULT_MOD_PACK' the default mod pack: $CTL_REASON" >&2
    return 1
  fi
  echo "  Default mod pack set (ID: $MOD_PACK_ID)"
}
