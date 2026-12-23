#!/usr/bin/env bash
# scripts/download-client.sh with curl and sleep stubbed: which failures are retried at once,
# which are waited out, and which end the download.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export WORK
mkdir "$WORK/bin"
# Each line of $WORK/answers is one request: "<curl exit> <HTTP status>".
cat > "$WORK/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$WORK/args"
cat >> "$WORK/config"
[ -s "$WORK/answers" ] || { echo "unexpected request" >> "$WORK/extra"; exit 0; }
read -r rc code < "$WORK/answers"
sed -i 1d "$WORK/answers"
[ -f "$WORK/archive" ] && echo kept >> "$WORK/partial" || echo none >> "$WORK/partial"
echo data >> "$WORK/archive"
printf '%s' "$code"
exit "$rc"
SH
printf '#!/usr/bin/env bash\necho "$1" >> "$WORK/sleeps"\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/curl" "$WORK/bin/sleep"
export PATH="$WORK/bin:$PATH"
export FACTORIO_USERNAME=user FACTORIO_TOKEN=secret-token FACTORIO_CLIENT_TAG=stable FACTORIO_CLIENT_BUILD=expansion

fail() { echo "FAIL: $*"; cat "$WORK/out"; exit 1; }
# run <answer>...: sets RC, and leaves the output in $WORK/out.
run() {
  rm -f "$WORK"/{args,config,extra,partial,archive,sleeps,answers}
  touch "$WORK/sleeps"
  printf '%s\n' "$@" > "$WORK/answers"
  RC=0
  bash -c 'set -eo pipefail; source "$1"; download_client "$WORK/archive"' _ \
    "$REPO_ROOT/scripts/download-client.sh" > "$WORK/out" 2>&1 || RC=$?
  [ ! -e "$WORK/extra" ] || fail "asked again after the last expected answer"
}
sleeps() { tr '\n' ' ' < "$WORK/sleeps"; }

echo "1: a download that works is asked for once, without the token in curl's arguments"
run "0 200"
[ "$RC" = 0 ] && [ -z "$(sleeps)" ] || fail "exit $RC, waited $(sleeps)"
if grep -q secret-token "$WORK/args" "$WORK/out"; then fail "the token is visible"; fi
grep -q 'stable/expansion/linux64?username=user&token=secret-token' "$WORK/config" || fail "wrong URL"

echo "2: a dropped connection resumes from the partial file after 5 s"
run "18 200" "56 206" "0 206"
[ "$RC" = 0 ] && [ "$(sleeps)" = "5 5 " ] || fail "exit $RC, waited $(sleeps)"
[ "$(tail -1 "$WORK/partial")" = kept ] || fail "the partial file was dropped"

echo "3: a refused range request starts over"
run "33 200" "0 200"
[ "$RC" = 0 ] && [ "$(tail -1 "$WORK/partial")" = none ] || fail "exit $RC, the partial file was kept"

echo "4: a connection that keeps dropping gives up after 30 attempts"
mapfile -t drops < <(for _ in $(seq 30); do echo "56 000"; done)
run "${drops[@]}"
[ "$RC" = 1 ] && [ "$(wc -l < "$WORK/sleeps")" -eq 29 ] || fail "exit $RC, $(wc -l < "$WORK/sleeps") waits"

echo "5: a rate limit is waited out, longer each time, and never ends the host"
mapfile -t limited < <(for _ in $(seq 40); do echo "22 429"; done)
run "${limited[@]}" "0 200"
[ "$RC" = 0 ] || fail "exit $RC"
[ "$(head -6 "$WORK/sleeps" | tr '\n' ' ')" = "60 120 240 480 900 900 " ] || fail "waited $(sleeps)"
[ "$(sort -n "$WORK/sleeps" | tail -1)" = 900 ] || fail "waited longer than 900 s"

echo "6: a server error is waited out too, and the partial file survives it"
run "18 200" "22 503" "0 206"
[ "$RC" = 0 ] && [ "$(sleeps)" = "5 60 " ] || fail "exit $RC, waited $(sleeps)"
[ "$(tail -1 "$WORK/partial")" = kept ] || fail "the partial file was dropped"

echo "7: a wrong login or version names the settings and is asked for rarely"
for code in 401 403 404; do
  run "22 $code" "0 200"
  [ "$RC" = 0 ] && [ "$(sleeps)" = "900 " ] || fail "$code: exit $RC, waited $(sleeps)"
  grep -q "ERROR: .*HTTP $code.*FACTORIO_USERNAME.*FACTORIO_CLIENT_TAG" "$WORK/out" || fail "$code: no usable message"
done
echo "PASS: download-client"
