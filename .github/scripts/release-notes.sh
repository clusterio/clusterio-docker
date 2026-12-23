#!/usr/bin/env bash
# Prints the change notices a revision pin releases: every CHANGELOG.md entry added since
# the previous pin. Run by .github/workflows/release-pin.yml in a checkout of the tagged
# commit with full history and tags.
#
#   release-notes.sh <tag> <repository url>
#
# The previous pin is the nearest <version>.r<N> tag in the tagged commit's history. Entries
# are counted, not matched by date: new ones go on top, and two pins can fall on one day. The
# entry that was on top at the previous pin is printed too when its text changed since, so a
# bullet added to it is not lost. Relative links to .md files get the repository url, because
# a GitHub Release does not resolve them.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: release-notes.sh <tag> <repository url>" >&2; exit 2; }
TAG=$1 URL=$2

count() { awk '/^## /{n++} END{print n+0}'; }
# sections <first> <last>: the entries at those positions, 1 being the top one.
sections() { awk -v first="$1" -v last="$2" '/^## /{n++} n>=first && n<=last'; }

NOW=$(cat CHANGELOG.md)
TOTAL=$(count <<< "$NOW")
[ "$TOTAL" -gt 0 ] || { echo "::error::CHANGELOG.md has no '## ' entry." >&2; exit 1; }

if PREVIOUS=$(git describe --tags --abbrev=0 --match '*.r[0-9]*' --exclude "$TAG" HEAD 2>/dev/null); then
  BEFORE=$(git show "$PREVIOUS:CHANGELOG.md")
  NEW=$((TOTAL - $(count <<< "$BEFORE")))
  [ "$NEW" -ge 0 ] || { echo "::error::CHANGELOG.md has fewer entries than at $PREVIOUS." >&2; exit 1; }
  if [ "$(sections $((NEW + 1)) $((NEW + 1)) <<< "$NOW")" != "$(sections 1 1 <<< "$BEFORE")" ]; then
    NEW=$((NEW + 1))
  fi
  echo "Changes since \`$PREVIOUS\`:"
else
  NEW=1
  echo "Change notice (top entry of \`CHANGELOG.md\`):"
fi
echo
if [ "$NEW" -eq 0 ]; then
  echo "No change notice was added."
  exit 0
fi
sections 1 "$NEW" <<< "$NOW" | sed -E "s@\]\(([A-Za-z0-9_./-]+\.md(#[^)]*)?)\)@](${URL}/blob/${TAG}/\1)@g"
