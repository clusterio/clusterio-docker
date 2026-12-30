#!/usr/bin/env bash
# Prints the change notices a revision pin releases: every CHANGELOG.md entry added since
# the previous stable pin. Run by .github/workflows/promote-release.yml in a checkout of the tagged
# commit with full history and tags.
#
#   release-notes.sh <tag> <repository url>
#
# Ignore prereleases, including the experimental tag on HEAD.
# The previous pin is the nearest <version>.r<N> tag in the tagged commit's history. New
# entries are those above the one that was on top at that pin. It is found by its text, not
# its date: two pins can fall on one day. When its text changed since, its place follows from
# the number of entries, and it is printed too, so a bullet added to it is not lost. Relative
# links to .md files get the repository url, because a GitHub Release does not resolve them.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: release-notes.sh <tag> <repository url>" >&2; exit 2; }
TAG=$1 URL=$2

count() { awk '/^## /{n++} END{print n+0}'; }
# sections <first> <last>: the entries at those positions, 1 being the top one.
sections() { awk -v first="$1" -v last="$2" '/^## /{n++} n>=first && n<=last'; }

NOW=$(cat CHANGELOG.md)
TOTAL=$(count <<< "$NOW")
[ "$TOTAL" -gt 0 ] || { echo "::error::CHANGELOG.md has no '## ' entry." >&2; exit 1; }

# Without the history the previous pin is not found, which looks the same as having none.
if [ "$(git rev-parse --is-shallow-repository)" != false ]; then
  echo "::error::release-notes.sh needs the full history and tags, this is a shallow checkout." >&2
  exit 1
fi

if PREVIOUS=$(git describe --tags --abbrev=0 --match '*.r[0-9]*' --exclude '*-*' --exclude "$TAG" HEAD 2>/dev/null); then
  BEFORE=$(git show "$PREVIOUS:CHANGELOG.md")
  LAST=$(sections 1 1 <<< "$BEFORE")
  NEW=0
  while [ "$NEW" -lt "$TOTAL" ] && [ "$(sections $((NEW + 1)) $((NEW + 1)) <<< "$NOW")" != "$LAST" ]; do
    NEW=$((NEW + 1))
  done
  if [ "$NEW" -eq "$TOTAL" ]; then
    NEW=$((TOTAL - $(count <<< "$BEFORE") + 1))
    [ "$NEW" -ge 1 ] || { echo "::error::CHANGELOG.md has fewer entries than at $PREVIOUS, and that pin's top entry is not among them." >&2; exit 1; }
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
