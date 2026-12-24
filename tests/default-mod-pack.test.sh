#!/bin/bash
# default-mod-pack.test.sh
#
# Asserts that scripts/default-mod-pack.sh creates a pack only when the controller said that
# there is none, and that each failure returns 1 with the controller's reason.
# `gosu` and `npx` are shimmed onto PATH; what clusterioctl prints was copied from 2.1.2.
#
# requires: bash, node, coreutils
# does not: run Docker or a controller. tests/consumer-smoke.mjs, case default-mod-pack, does.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILURES=0
mkdir -p "$WORK/bin"
sed "s|/scripts/|$REPO_ROOT/scripts/|g" "$REPO_ROOT/scripts/default-mod-pack.sh" > "$WORK/lib.sh"

printf '#!/bin/bash\nshift\nexec "$@"\n' > "$WORK/bin/gosu"
# STUB_FAIL names the command that fails with STUB_ERR, STUB_HANG one that never answers.
cat > "$WORK/bin/npx" <<'SH'
#!/bin/bash
args="$*"
printf '%s\n' "$args" >> "$CALL_LOG"
if [ -n "${STUB_HANG:-}" ] && [[ "$args" == *"$STUB_HANG"* ]]; then exec tail -f /dev/null; fi
if [ -n "${STUB_FAIL:-}" ] && [[ "$args" == *"$STUB_FAIL"* ]]; then
  if [[ "$args" == *"--output json"* ]]; then
    printf '{"error":"CommandError","message":"%s"}\n' "$STUB_ERR"
  else
    printf '[error] Error sending request: %s\n' "$STUB_ERR" >&2
  fi
  exit 1
fi
case "$args" in
  *"mod-pack list"*) printf '%s\n' "${STUB_PACKS:-[]}" ;;
  *"mod-pack create"*) echo '{"id":77,"name":"created"}' ;;
  *) echo "Command ran successfully" ;;
esac
SH
chmod +x "$WORK/bin/gosu" "$WORK/bin/npx"

# run <function call> [VAR=value...]: leaves the output in $out, the calls in $calls, the
# exit status in $rc and the id it found in $id.
run() {
  local call="$1"; shift
  : > "$WORK/calls"
  [ "${KEEP_BEGUN:-}" = yes ] || rm -f "$WORK/begun"
  rc=0
  out=$(timeout -k 5 60 env PATH="$WORK/bin:$PATH" CALL_LOG="$WORK/calls" CONTROL_CONFIG=/none MOD_PACK_BEGUN="$WORK/begun" \
    DEFAULT_MOD_PACK="Space Age Mine" DEFAULT_FACTORIO_VERSION=2.1 "$@" \
    bash -c "set -eo pipefail; source '$WORK/lib.sh'; rc=0; $call || rc=\$?; echo \"id=\$MOD_PACK_ID\"; exit \$rc" 2>&1) || rc=$?
  id=$(sed -n 's/^id=//p' <<<"$out")
  calls=$(cat "$WORK/calls")
}
# check <description> <condition...>
check() {
  local what="$1"; shift
  if "$@"; then echo "PASS: $what"; else
    echo "FAIL: $what (exit $rc)" >&2; sed 's/^/    /' <<<"$out" >&2; sed 's/^/    call: /' <<<"$calls" >&2
    FAILURES=$((FAILURES + 1))
  fi
}
created() { grep -q "mod-pack create" <<<"$calls"; }
ok() { [ "$rc" -eq 0 ]; }
failed_without_pack() { [ "$rc" -eq 1 ] && [ -z "$id" ] && ! created; }
says() { grep -qF -- "$1" <<<"$out"; }

OWN='[{"name":"Base Game 2.1","id":5},{"name":"Space Age Mine","id":42}]'

run "resolve_default_mod_pack true" STUB_PACKS="$OWN"
found() { ok && [ "$id" = 42 ] && ! created; }
check "a pack that exists is used, and none is created" found

run "resolve_default_mod_pack true" STUB_PACKS='[{"name":"Base Game 2.1","id":5}]'
made() { ok && [ "$id" = 77 ] && [ "$(grep -c "mod-pack create Space Age Mine 2.1 " <<<"$calls")" -eq 1 ] \
  && grep -q "mod-pack edit 77 --enable-mods space-age elevated-rails quality recycler" <<<"$calls"; }
check "a missing pack is created once, with the DLC mods that its name asks for" made

run "resolve_default_mod_pack false" STUB_PACKS='[]'
left_empty() { ok && [ -z "$id" ] && ! created; }
check "a missing pack is not created on a cluster that is already set up" left_empty

run "resolve_default_mod_pack true" STUB_FAIL="mod-pack list" STUB_ERR="Session timed out"
no_answer() { failed_without_pack && says "ERROR: could not ask the controller for its mod packs: Session timed out"; }
check "a list that fails creates no second pack and shows the reason" no_answer

run "resolve_default_mod_pack true" STUB_PACKS="Loaded 6 plugins from plugin-list.json"
unreadable() { failed_without_pack && says "ERROR: could not read the controller's list of mod packs"; }
check "a list that can't be read creates no second pack" unreadable

run "resolve_default_mod_pack true" STUB_HANG="mod-pack list" CTL_ACTION_TIMEOUT=1
hung() { failed_without_pack && says "no answer within 1s"; }
check "a list that never comes ends at the time limit and creates no second pack" hung

# The controller created the pack, but the answer never came.
run "resolve_default_mod_pack true" STUB_HANG="mod-pack create" CTL_ACTION_TIMEOUT=1
KEEP_BEGUN=yes run "resolve_default_mod_pack true" STUB_PACKS="$OWN"
finished() { ok && [ "$id" = 42 ] && ! created && grep -q "mod-pack edit 42 --enable-mods" <<<"$calls" && [ ! -e "$WORK/begun" ]; }
check "a pack that an earlier start left without its DLC mods gets them" finished
KEEP_BEGUN=yes run "resolve_default_mod_pack true" STUB_PACKS="$OWN"
untouched() { ok && ! grep -q "mod-pack edit" <<<"$calls"; }
check "once finished, the pack is not changed again" untouched

VERSION_ERR="factorio-version must match the format digit.digit[.digit]"
run "resolve_default_mod_pack true" DEFAULT_FACTORIO_VERSION=v2.1 STUB_FAIL="mod-pack create" STUB_ERR="$VERSION_ERR"
refused() { [ "$rc" -eq 1 ] && [ -z "$id" ] && says "for Factorio 'v2.1'" && says "$VERSION_ERR" && ! grep -q "mod-pack edit" <<<"$calls"; }
check "a pack that Clusterio refuses to create shows the value and the reason" refused

run "resolve_default_mod_pack true" STUB_FAIL="mod-pack edit" STUB_ERR="Mod recycler does not exist"
no_dlc() { [ "$rc" -eq 1 ] && says "ERROR: could not enable the DLC mods" && says "Mod recycler does not exist" && [ -e "$WORK/begun" ]; }
check "DLC mods that can't be enabled are a failure with the reason, which the next start repeats" no_dlc

run "resolve_default_mod_pack true" DEFAULT_FACTORIO_VERSION=2.0
older() { ok && grep -q "mod-pack edit 77 --enable-mods space-age elevated-rails quality --config" <<<"$calls"; }
check "a pack for Factorio 2.0 gets the three DLC mods that exist there" older
run "resolve_default_mod_pack true" DEFAULT_FACTORIO_VERSION=2.1.28
newer() { ok && grep -q "quality recycler --config" <<<"$calls"; }
check "a pack for a 2.1 patch version gets all four" newer

run "MOD_PACK_ID=42; set_default_mod_pack"
was_set() { ok && grep -q "controller config set controller.default_mod_pack_id 42" <<<"$calls"; }
check "the pack becomes the controller's default" was_set

run "MOD_PACK_ID=42; set_default_mod_pack" STUB_FAIL="controller config set" STUB_ERR="Permission denied"
not_set() { [ "$rc" -eq 1 ] && says "ERROR: could not make 'Space Age Mine' the default mod pack" && says "Permission denied"; }
check "a default that can't be set returns 1 with the reason" not_set

[ "$FAILURES" -eq 0 ] || { echo "default mod pack test: $FAILURES failure(s)" >&2; exit 1; }
echo "default mod pack test: all checks passed"
