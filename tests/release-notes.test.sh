#!/bin/bash
# No Docker and no network: .github/scripts/release-notes.sh in a throwaway git repository.
# Covers which CHANGELOG.md entries end up in the GitHub Release of a revision pin.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
cd "$WORK"
git init -q .

# commit <entry>...: a changelog with these entries, top first, each "<heading>|<body>".
commit() {
  { echo "# Changelog"; echo; echo "Format: \`## YYYY-MM-DD\` heading."; echo
    for entry in "$@"; do printf '## %s\n\n- %s\n\n' "${entry%%|*}" "${entry#*|}"; done; } > CHANGELOG.md
  git add CHANGELOG.md; git commit -q --allow-empty -m c
}
notes() { bash "$REPO_ROOT/.github/scripts/release-notes.sh" "$1" https://git.test/o/r > out 2> err; }
fail() { echo "FAIL: $1"; cat out err; exit 1; }
has() { grep -qF -- "$1" out || fail "missing: $1"; }
lacks() { if grep -qF -- "$1" out; then fail "should not be there: $1"; fi; }

echo "1: no earlier pin: the top entry"
commit "2026-01-02|second" "2026-01-01|first"
git tag 1.0.0-r9   # the retired hyphen scheme is not a revision pin
git tag 1.0.0.r1-exp.1
git tag 1.0.0.r1
notes 1.0.0.r1 || fail "refused"
has "- second"; lacks "- first"; has "top entry"

echo "2: every entry since the previous pin, newest first"
commit "2026-01-05|fifth" "2026-01-04|fourth" "2026-01-03|third" "2026-01-02|second" "2026-01-01|first"
# A superseded preview and the approved attempt must both be ignored.
git tag 1.0.0.r2-exp.1
git tag 1.0.0.r2-exp.2
git tag 1.0.0.r2
notes 1.0.0.r2 || fail "refused"
has "Changes since \`1.0.0.r1\`"; has "## 2026-01-05"; lacks "- second"; lacks "Format:"
[ "$(grep '^- ' out | tr -d '\n')" = "- fifth- fourth- third" ] || fail "wrong entries or order"

echo "3: a new entry with the date of the previous pin's top entry"
commit "2026-01-05|same day" "2026-01-05|fifth" "2026-01-04|fourth" "2026-01-03|third" "2026-01-02|second" "2026-01-01|first"
git tag 1.0.0.r3
notes 1.0.0.r3 || fail "refused"
has "- same day"; lacks "- fifth"

echo "4: a change to the entry that was already on top is not lost"
commit "2026-01-05|same day, and more" "2026-01-05|fifth" "2026-01-04|fourth" "2026-01-03|third" "2026-01-02|second" "2026-01-01|first"
git tag 1.0.0.r4
notes 1.0.0.r4 || fail "refused"
has "- same day, and more"; lacks "- fifth"

echo "5: nothing new since the previous pin"
commit "2026-01-05|same day, and more" "2026-01-05|fifth" "2026-01-04|fourth" "2026-01-03|third" "2026-01-02|second" "2026-01-01|first"
git tag 1.0.0.r5
notes 1.0.0.r5 || fail "refused"
has "No change notice was added."; lacks "same day"

echo "6: links to files in the repository work outside it"
commit "2026-01-06|[a](README.md#x-y) [b](docs/b.md) [c](https://c.test/c.md) [d](#e)" "2026-01-05|same day, and more" \
  "2026-01-05|fifth" "2026-01-04|fourth" "2026-01-03|third" "2026-01-02|second" "2026-01-01|first"
git tag 2.0.0.r1
notes 2.0.0.r1 || fail "refused"
has "[a](https://git.test/o/r/blob/2.0.0.r1/README.md#x-y) [b](https://git.test/o/r/blob/2.0.0.r1/docs/b.md) [c](https://c.test/c.md) [d](#e)"

echo "7: old entries were removed: no new entry is lost"
commit "2026-01-09|ninth" "2026-01-08|eighth" "2026-01-07|seventh" \
  "2026-01-06|[a](README.md#x-y) [b](docs/b.md) [c](https://c.test/c.md) [d](#e)" "2026-01-05|same day, and more"
git tag 2.0.0.r2-exp.1
git tag 2.0.0.r2
notes 2.0.0.r2 || fail "refused"
[ "$(grep '^- ' out | tr -d '\n')" = "- ninth- eighth- seventh" ] || fail "wrong entries or order"

echo "8: the previous pin's top entry is gone and entries were removed: refused"
commit "2026-01-01|first"
git tag 2.0.0.r3
if notes 2.0.0.r3; then fail "a changelog without a known starting point was accepted"; fi
grep -q "fewer entries than at 2.0.0.r2" err || fail "the error does not say why"

echo "9: a shallow checkout is refused, not taken for one without an earlier pin"
git clone -q --depth 1 --branch 2.0.0.r2 "file://$PWD" shallow 2>/dev/null
(cd shallow; if notes 2.0.0.r2; then fail "a shallow checkout was accepted"; fi
  grep -q "shallow checkout" err || fail "the error does not say why")

echo "PASS: release-notes"
