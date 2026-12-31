#!/bin/bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/.github/scripts/resolve-next-pin.sh"

run_case() {
  local tags="$1"; shift
  printf '%s\n' "$tags" | bash "$SCRIPT" "$@"
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" != "$want" ]; then
    echo "FAIL ($label): got [$got], want [$want]" >&2
    exit 1
  fi
  echo "PASS: $label"
}

assert_eq "first revision for new Clusterio version" \
  "$(run_case $'2.1.1.r9\nv2.0.0' 2.1.2 '' '')" \
  $'tag=2.1.2.r1\nexp_tag=2.1.2.r1-exp.1'

assert_eq "auto-increment next .rN and ignore -exp tags for stable max" \
  "$(run_case $'2.1.2.r5\n2.1.2.r7\n2.1.2.r8-exp.1\n2.1.2.r8-exp.2' 2.1.2 '' '')" \
  $'tag=2.1.2.r8\nexp_tag=2.1.2.r8-exp.3'

assert_eq "explicit tag override with auto-increment exp_number" \
  "$(run_case $'2.1.2.r7\n2.1.2.r9-exp.1' 2.1.2 2.1.2.r9 '')" \
  $'tag=2.1.2.r9\nexp_tag=2.1.2.r9-exp.2'

assert_eq "explicit tag and explicit exp_number override" \
  "$(run_case $'2.1.2.r7' 2.1.2 2.1.2.r8 4)" \
  $'tag=2.1.2.r8\nexp_tag=2.1.2.r8-exp.4'

if printf '' | bash "$SCRIPT" 2.1.2 2.1.1.r1 '' 2>/dev/null; then
  echo "FAIL: mismatched version prefix should be rejected" >&2
  exit 1
fi
echo "PASS: mismatched version prefix rejected"

if printf '' | bash "$SCRIPT" 2.1.2 2.1.2.r8 0 2>/dev/null; then
  echo "FAIL: zero exp_number should be rejected" >&2
  exit 1
fi
echo "PASS: zero exp_number rejected"
