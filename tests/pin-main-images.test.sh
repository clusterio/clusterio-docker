#!/bin/bash
# Stubbed, no Docker and no registry: .github/scripts/pin-main-images.sh against a fake
# `docker buildx imagetools` that keeps tags and labels in files. Covers which images get a
# pin tag and when nothing may be tagged. That the real `imagetools create
# --prefer-index=false` keeps the digest is not something a stub can show; the script's
# read-back check is what fails a run where it does not (case 6 simulates that).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
export STATE="$WORK/state"
cat > "$WORK/bin/docker" <<'SH'
#!/bin/bash
key() { printf '%s' "$1" | tr '/:@' '___'; }
[ "$1 $2" = "buildx imagetools" ] || { echo "unexpected docker call: $*" >&2; exit 64; }
case "$3" in
  inspect)
    ref=$4 format=$6
    if [ "$ref" = "${STUB_UNREADABLE:-}" ]; then echo "ERROR: $ref: unexpected status 503" >&2; exit 1; fi
    case "$ref" in
      *@*) digest=${ref#*@};;
      *) [ -f "$STATE/$(key "$ref")" ] || { echo "ERROR: $ref: not found" >&2; exit 1; }
         digest=$(cat "$STATE/$(key "$ref")");;
    esac
    case "$format" in
      *Digest*) echo "$digest";;
      *revision*) cat "$STATE/revision_${digest#sha256:}";;
      *) echo "unexpected format: $format" >&2; exit 64;;
    esac;;
  create)
    [ "$4" = "--prefer-index=false" ] && [ "$5" = "--tag" ] || { echo "unexpected create call: $*" >&2; exit 64; }
    if [ "$6" = "${STUB_FAIL_CREATE:-}" ]; then echo "registry write failed: $6" >&2; exit 1; fi
    digest=${7#*@}
    # A buildx that wraps the image in an index gives the tag a digest of its own.
    if [ -n "${STUB_WRAPS_IN_INDEX:-}" ]; then digest=sha256:wrapped; fi
    echo "$digest" > "$STATE/$(key "$6")"
    echo "$6" >> "$STATE/created";;
  *) echo "unexpected docker call: $*" >&2; exit 64;;
esac
SH
chmod +x "$WORK/bin/docker"
export PATH="$WORK/bin:$PATH"

A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
C=registry.test/x-controller H=registry.test/x-host
key() { printf '%s' "$1" | tr '/:@' '___'; }
# publish <image> <digest> <commit>: what a main run leaves in the registry.
publish() { echo "sha256:$2" > "$STATE/$(key "$1:main")"; echo "$3" > "$STATE/revision_$2"; }
reset() { rm -rf "$STATE"; mkdir -p "$STATE"; : > "$STATE/created"; publish "$C" c1 "$A"; publish "$H" h1 "$A"; }
tag_of() { cat "$STATE/$(key "$1")" 2>/dev/null || true; }
created() { wc -l < "$STATE/created" | tr -d ' '; }
pin() { bash "$REPO_ROOT/.github/scripts/pin-main-images.sh" "$@" > "$WORK/out" 2> "$WORK/err"; }
fail() { echo "FAIL: $1"; cat "$WORK/out" "$WORK/err"; exit 1; }

echo "1: both images built from the selected commit get the pin tag, by digest"
reset
pin 9.9.9.r1-exp.1 "$A" "$C" "$H" || fail "the pin was refused"
[ "$(tag_of "$C:9.9.9.r1-exp.1")" = sha256:c1 ] && [ "$(tag_of "$H:9.9.9.r1-exp.1")" = sha256:h1 ] || fail "the pin tags do not name main's digests"

echo "2: running it again changes nothing"
pin 9.9.9.r1-exp.1 "$A" "$C" "$H" || fail "a second run was refused"
[ "$(created)" = 2 ] || fail "a second run tagged again"

echo "3: main was built from another commit: nothing is tagged"
reset
if pin 9.9.9.r1-exp.1 "$B" "$C" "$H"; then fail "a pin of a commit main was not built from was accepted"; fi
[ "$(created)" = 0 ] || fail "something was tagged"
grep -q "was built from commit '$A', not from $B" "$WORK/err" || fail "the error does not name both commits"

echo "4: only one image is from the selected commit: neither is tagged"
reset; publish "$H" h2 "$B"
if pin 9.9.9.r1-exp.1 "$A" "$C" "$H"; then fail "a half-published commit was pinned"; fi
[ "$(created)" = 0 ] || fail "the controller was tagged although the host was refused"

echo "5: the pin tag already names another image: refused"
reset
pin 9.9.9.r1-exp.1 "$A" "$C" "$H" || fail "the pin was refused"
publish "$C" c2 "$B"; publish "$H" h2 "$B"
if pin 9.9.9.r1-exp.1 "$B" "$C" "$H"; then fail "an existing pin was moved"; fi
[ "$(tag_of "$C:9.9.9.r1-exp.1")" = sha256:c1 ] || fail "the existing pin changed"
grep -q "A pin is immutable" "$WORK/err" || fail "the error does not say why"

echo "5b: only the host's pin tag names another image: the controller is not tagged either"
reset; echo sha256:other > "$STATE/$(key "$H:9.9.9.r1-exp.1")"
if pin 9.9.9.r1-exp.1 "$A" "$C" "$H"; then fail "a pin that names another host image was accepted"; fi
[ "$(created)" = 0 ] || fail "the controller was tagged although the host pin was refused"

echo "5c: the pin tag cannot be read for another reason than being absent: nothing is tagged"
reset
if STUB_UNREADABLE="$H:9.9.9.r1-exp.1" pin 9.9.9.r1-exp.1 "$A" "$C" "$H"; then fail "an unreadable pin tag was taken as free"; fi
[ "$(created)" = 0 ] || fail "something was tagged although a pin tag could not be read"
grep -q "Could not tell whether $H:9.9.9.r1-exp.1 already exists" "$WORK/err" || fail "the error does not name the unreadable tag"

echo "6: a tag that names another digest after tagging fails the run"
reset
if STUB_WRAPS_IN_INDEX=1 pin 9.9.9.r1-exp.1 "$A" "$C" "$H"; then fail "a changed digest was accepted"; fi
grep -q "after tagging; expected sha256:c1" "$WORK/err" || fail "the read-back check did not report the digest"

echo "7: an image main never published: refused"
reset
if pin 9.9.9.r1-exp.1 "$A" "$C" registry.test/x-missing; then fail "a missing image was accepted"; fi
[ "$(created)" = 0 ] || fail "something was tagged"

# Simulate the two approved pins before exercising alias updates in isolation.
release_pair() {
  pin "$1-exp.1" "$2" "$C" "$H" || fail "preview failed"
  pin --from "$1-exp.1" "$1" "$2" "$C" "$H" || fail "production pin failed"
}

echo "8: stable moves to the released pair even if main has advanced, and retries are harmless"
reset
release_pair 9.9.9.r1 "$A"
[ ! -f "$STATE/$(key "$C:stable")" ] || fail "immutable pin moved stable before release"
publish "$C" c2 "$B"; publish "$H" h2 "$B"
pin --promote-stable 9.9.9.r1 "$A" "$C" "$H" || fail "could not promote the first release"
[ "$(tag_of "$C:stable")" = sha256:c1 ] && [ "$(tag_of "$H:stable")" = sha256:h1 ] || fail "stable followed main"
release_pair 9.9.9.r2 "$B"
pin --promote-stable 9.9.9.r2 "$B" "$C" "$H" || fail "could not advance stable"
pin --promote-stable 9.9.9.r2 "$B" "$C" "$H" || fail "promotion retry failed"
[ "$(created)" = 12 ] && [ "$(tag_of "$C:stable")" = sha256:c2 ] && [ "$(tag_of "$H:stable")" = sha256:h2 ] || fail "wrong stable tags"
[ "$(tag_of "$C:9.9.9.r1")" = sha256:c1 ] && [ "$(tag_of "$H:9.9.9.r1")" = sha256:h1 ] || fail "old pins moved"

echo "9: missing or mismatched pins, unreadable aliases and invalid tags block promotion"
reset
release_pair 9.9.9.r1 "$A"
if pin --promote-stable 9.9.9.r1 "$B" "$C" "$H"; then fail "wrong revision promoted"; fi
if STUB_UNREADABLE="$H:stable" pin --promote-stable 9.9.9.r1 "$A" "$C" "$H"; then fail "unreadable stable ignored"; fi
if pin --promote-stable 9.9.9.r1 "$A" "$C" registry.test/missing; then fail "missing pin ignored"; fi
for tag in stable latest 9.9.9.r0 9.9.9.r1junk 9.9.9-beta.r1; do
  if pin --promote-stable "$tag" "$A" "$C" "$H"; then fail "invalid stable source $tag"; fi
done
[ "$(created)" = 4 ] || fail "refused promotion changed a tag"
if STUB_WRAPS_IN_INDEX=1 pin --promote-stable 9.9.9.r1 "$A" "$C" "$H"; then fail "alias read-back mismatch accepted"; fi
pin --promote-stable 9.9.9.r1 "$A" "$C" "$H" || fail "could not repair an interrupted promotion"
[ "$(tag_of "$C:stable")" = sha256:c1 ] && [ "$(tag_of "$H:stable")" = sha256:h1 ] || fail "retry left a split pair"

echo "10: experimental -> stable promotion keeps the exact soak digest even after main advances"
reset
pin 9.9.9.r3-exp.1 "$A" "$C" "$H" || fail "experimental pin failed"
pin --promote-experimental 9.9.9.r3-exp.1 "$A" "$C" "$H" || fail "experimental promotion failed"
[ "$(tag_of "$C:experimental")" = sha256:c1 ] && [ "$(tag_of "$H:experimental")" = sha256:h1 ] || fail "wrong experimental tags"
# Advance :main while experimental is soaking
publish "$C" c2 "$B"; publish "$H" h2 "$B"
# Prerelease cannot become stable, latest, or version alias
for flag in --promote-stable --promote-latest --promote-version; do
  if pin "$flag" 9.9.9.r3-exp.1 "$A" "$C" "$H"; then fail "experimental tag passed $flag"; fi
done
# Pin final production tag FROM the immutable experimental pin (NOT :main!)
pin --from 9.9.9.r3-exp.1 9.9.9.r3 "$A" "$C" "$H" || fail "promoting from experimental pin failed"
[ "$(tag_of "$C:9.9.9.r3")" = sha256:c1 ] && [ "$(tag_of "$H:9.9.9.r3")" = sha256:h1 ] || fail "final pin followed main instead of experimental"
for flag in --promote-stable --promote-latest --promote-version; do
  pin "$flag" 9.9.9.r3 "$A" "$C" "$H" || fail "$flag failed for final pin"
done
[ "$(tag_of "$C:stable")" = sha256:c1 ] && [ "$(tag_of "$H:stable")" = sha256:h1 ] || fail "wrong stable digest"
[ "$(tag_of "$C:latest")" = sha256:c1 ] && [ "$(tag_of "$H:latest")" = sha256:h1 ] || fail "wrong latest digest"
[ "$(tag_of "$C:9.9.9")" = sha256:c1 ] && [ "$(tag_of "$H:9.9.9")" = sha256:h1 ] || fail "wrong version alias digest"

echo "11: production requires an immutable attempt of the same revision"
reset
if pin 9.9.9.r3 "$A" "$C" "$H"; then fail "direct production pin from main"; fi
pin 9.9.9.r2-exp.1 "$A" "$C" "$H" || fail "preview failed"
for source in main experimental 9.9.9.r2-exp.1 9.9.9.r3-exp.0; do
  if pin --from "$source" 9.9.9.r3 "$A" "$C" "$H"; then fail "accepted $source"; fi
  grep -q 'requires --from' "$WORK/err" || fail "wrong rejection for $source"
done
[ "$(created)" = 2 ] || fail "direct production pin wrote tags"

# Execute the actual run blocks with the fake registry. A failing pin piped to
# tee must end the step before any other alias or the GitHub Release step.
workflow="$REPO_ROOT/.github/workflows/promote-release.yml"
extract_step() {
  local step="$1"
  awk -v id="$step" '
    $0 == "        id: " id { found=1 }
    found && /^        run: \|$/ { body=1; next }
    body && NF && !/^          / { exit }
    body { sub(/^          /,""); print }
  ' "$workflow" > "$WORK/step"
  [ -s "$WORK/step" ] || fail "missing $step step"
}
run_step() {
  extract_step "$1"
  grep -q 'pin-main-images.sh' "$WORK/step" || fail "missing $1 promotion"
  (cd "$REPO_ROOT" && GITHUB_EVENT_NAME=workflow_dispatch REGISTRY=registry.test CONTROLLER_IMAGE=x-controller HOST_IMAGE=x-host \
    TAG=9.9.9.r3 EXP_TAG=9.9.9.r3-exp.1 COMMIT="$A" GITHUB_STEP_SUMMARY="$WORK/summary" \
    bash -e "$WORK/step") > "$WORK/out" 2> "$WORK/err"
}

echo "12: registry failures stop the workflow immediately, including through tee"
reset
if STUB_FAIL_CREATE="$C:9.9.9.r3-exp.1" run_step promote_experimental; then fail "preview failure was hidden"; fi
grep -q 'Failed to promote' "$WORK/err" || fail "missing experimental error"
[ "$(created)" = 0 ] || fail "continued after preview failure"
run_step promote_experimental || fail "could not publish preview"
publish "$C" c2 "$B"; publish "$H" h2 "$B"
if STUB_FAIL_CREATE="$H:9.9.9.r3" run_step promote_stable; then fail "production pin failure was hidden"; fi
[ "$(created)" = 5 ] && [ -z "$(tag_of "$C:stable")" ] || fail "continued after pin failure"
if STUB_FAIL_CREATE="$H:stable" run_step promote_stable; then fail "alias failure was hidden"; fi
grep -q "Failed to promote .* to $H:stable" "$WORK/err" || fail "missing stable error"
[ "$(created)" = 7 ] && [ -z "$(tag_of "$C:latest")" ] || fail "continued after stable failure"
run_step promote_stable || fail "retry failed"
for alias in stable latest 9.9.9; do
  [ "$(tag_of "$C:$alias")" = sha256:c1 ] && [ "$(tag_of "$H:$alias")" = sha256:h1 ] || fail "$alias lost the preview"
done

echo "13: release dispatch requires main and two verified reviewer rules"
extract_step verify_approvals
cat > "$WORK/bin/gh" <<'SH'
#!/bin/bash
if [ "$1 $2" = "run list" ]; then
  [[ "$*" == *"--workflow docker-build.yml --branch main --event push --commit $EXPECTED_COMMIT "* ]] || exit 1
  echo "${BUILD_STATE-completed success}"
  exit 0
fi
case "$2" in
  */approve-experimental) echo "$PREVIEW_REVIEWERS" ;;
  */approve-stable) [ "$STABLE_REVIEWERS" != missing ] || exit 1; echo "$STABLE_REVIEWERS" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$WORK/bin/gh"
verify_gates() {
  GITHUB_EVENT_NAME="${4:-workflow_dispatch}" GITHUB_REF="refs/$1" GITHUB_REPOSITORY=test/repo PREVIEW_REVIEWERS="$2" STABLE_REVIEWERS="$3" \
    bash "$WORK/step" > "$WORK/out" 2> "$WORK/err"
}
if verify_gates heads/other 1 1; then fail "allowed a dispatch off main"; fi
if verify_gates heads/main 0 1; then fail "missing preview reviewers accepted"; fi
if verify_gates heads/main 1 0; then fail "missing stable reviewers accepted"; fi
if verify_gates heads/main 1 missing; then fail "missing environment accepted"; fi
verify_gates heads/main 1 2 || fail "protected release refused"
preview=tags/9.9.9.r3-exp.12
if verify_gates "$preview" 1 1; then fail "manual dispatch on a tag"; fi
if verify_gates heads/main 1 1 push; then fail "branch push accepted"; fi
if verify_gates "$preview" 0 1 push; then fail "tag bypassed preview reviewers"; fi
if verify_gates "$preview" 1 0 push; then fail "tag bypassed stable reviewers"; fi
verify_gates "$preview" 1 1 push || fail "protected preview refused"

echo "14: tag and manual runs resolve the same approved candidate, even if main advances"
extract_step resolve
# Keep all test commits and tags inside the disposable fixture, like release-notes.test.sh.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
mkdir "$WORK/fixture"
cd "$WORK/fixture"
git init -q -b main
echo 'ARG CLUSTERIO_VERSION=9.9.9' > Dockerfile.host
git add Dockerfile.host
git commit -qm candidate
candidate=$(git rev-parse HEAD)
git tag -a 9.9.9.r3-exp.12 -m preview
git tag 9.9.9.r3-exp.13
git commit -q --allow-empty -m later
tip=$(git rev-parse HEAD)
git update-ref refs/remotes/origin/main "$tip"
resolve() {
  git checkout -q main || fail "fixture checkout failed"
  : > "$WORK/outputs"
  GITHUB_EVENT_NAME="$1" GITHUB_REF="refs/$2" GITHUB_SHA="$3" EXPECTED_COMMIT="$4" \
    INPUT_TAG="${5:-}" INPUT_EXP="${6:-}" INPUT_COMMIT="${7:-}" \
    GITHUB_OUTPUT="$WORK/outputs" GITHUB_STEP_SUMMARY="$WORK/summary" \
    bash "$WORK/step" > "$WORK/out" 2> "$WORK/err"
}
resolve push "$preview" "$candidate" "$candidate" || fail "annotated preview refused"
printf 'commit=%s\ntag=9.9.9.r3\nexp_tag=9.9.9.r3-exp.12\nclusterio_version=9.9.9\n' "$candidate" > "$WORK/expected"
cmp "$WORK/expected" "$WORK/outputs" || fail "tag resolved to the wrong release"
resolve workflow_dispatch heads/main "$tip" "$candidate" 9.9.9.r3 12 "$candidate" || fail "manual run refused"
cmp "$WORK/expected" "$WORK/outputs" || fail "manual and tag runs differ"
resolve push tags/9.9.9.r3-exp.13 "$candidate" "$candidate" || fail "lightweight preview refused"
resolve workflow_dispatch heads/main "$tip" "$tip" 9.9.9.r4 1 || fail "manual default commit refused"
grep -qx "commit=$tip" "$WORK/outputs" || fail "manual run missed the main tip"

echo "14b: manual dispatch with blank tag and exp_number auto-increments next .rN and -exp.M"
git tag 9.9.9.r2 "$candidate"
git tag 9.9.9.r3-exp.14 "$candidate"
resolve workflow_dispatch heads/main "$tip" "$tip" "" "" || fail "blank auto-increment dispatch refused"
printf 'commit=%s\ntag=9.9.9.r3\nexp_tag=9.9.9.r3-exp.15\nclusterio_version=9.9.9\n' "$tip" > "$WORK/expected_auto"
cmp "$WORK/expected_auto" "$WORK/outputs" || fail "auto-increment resolved wrong next pin/exp"
resolve workflow_dispatch heads/main "$tip" "$tip" 9.9.9.r5 "" || fail "explicit tag with blank exp_number refused"
printf 'commit=%s\ntag=9.9.9.r5\nexp_tag=9.9.9.r5-exp.1\nclusterio_version=9.9.9\n' "$tip" > "$WORK/expected_override"
cmp "$WORK/expected_override" "$WORK/outputs" || fail "explicit tag override resolved wrong exp_number"

echo "15: malformed, changed, unrelated and unverified tags cannot reach approval"
for name in 9.9.9.r3 9.9.9.r3-exp.0 9.9.9.r0-exp.1 9.9.9.r3-exp.01 9.9.9.r3-exp.1junk 8.8.8.r3-exp.1; do
  git tag "$name" "$candidate"
  if resolve push "tags/$name" "$candidate" "$candidate"; then fail "accepted $name"; fi
done
if resolve push "$preview" "$tip" "$tip"; then fail "accepted a moved tag"; fi
if resolve push tags/9.9.9.r3-exp.99 "$tip" "$tip"; then fail "accepted a deleted tag"; fi
git commit -q --allow-empty -m unmerged
unmerged=$(git rev-parse HEAD)
git tag 9.9.9.r4-exp.1
if resolve push tags/9.9.9.r4-exp.1 "$unmerged" "$unmerged"; then fail "accepted unmerged commit"; fi
grep -q 'not on main' "$WORK/out" || fail "missing ancestry check"
for state in '' 'completed failure' 'in_progress '; do
  if BUILD_STATE="$state" resolve push "$preview" "$candidate" "$candidate"; then fail "accepted CI state '$state'"; fi
  [ ! -s "$WORK/outputs" ] || fail "unverified release produced outputs"
done

echo "16: a tag changed during approval stops before the first registry write"
extract_step promote_experimental
publish_preview() {
  (cd "$REPO_ROOT" && GIT_DIR="$WORK/fixture/.git" GITHUB_EVENT_NAME=push \
    REGISTRY=registry.test CONTROLLER_IMAGE=x-controller HOST_IMAGE=x-host \
    EXP_TAG=9.9.9.r3-exp.12 COMMIT="$1" GITHUB_STEP_SUMMARY="$WORK/summary" \
    bash "$WORK/step") > "$WORK/out" 2> "$WORK/err"
}
reset
publish "$C" c1 "$candidate"; publish "$H" h1 "$candidate"
git update-ref "refs/$preview" "$tip"
if publish_preview "$candidate"; then fail "tag move during approval ignored"; fi
[ "$(created)" = 0 ] || fail "registry changed before rechecking the tag"
git update-ref "refs/$preview" "$candidate"
publish_preview "$candidate" || fail "approved tag promotion failed"
[ "$(created)" = 4 ] && [ "$(tag_of "$H:experimental")" = sha256:h1 ] || fail "bad preview tags"

echo "PASS: pin-main-images"
