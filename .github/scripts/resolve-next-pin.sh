#!/bin/bash
# Resolve the next production revision pin (<V>.r<N>) and experimental attempt (<tag>-exp.<M>)
# from git tags when workflow_dispatch inputs are left blank.
#
# Usage:
#   resolve-next-pin.sh <clusterio_version> [input_tag] [input_exp]
# Reads existing tag names (one per line) from stdin, or runs `git tag --list` if stdin is a tty.
# Outputs two lines:
#   tag=<V>.r<N>
#   exp_tag=<V>.r<N>-exp.<M>
set -euo pipefail

V="${1:-}"
INPUT_TAG="${2:-}"
INPUT_EXP="${3:-}"

[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected semantic CLUSTERIO_VERSION like 2.1.2 (got '$V')." >&2; exit 1; }

if [ -t 0 ]; then
  TAGS="$(git tag --list)"
else
  TAGS="$(cat)"
fi

if [ -z "$INPUT_TAG" ]; then
  MAX_R=0
  while IFS= read -r t; do
    if [[ "$t" == "$V".r* ]]; then
      REST="${t#"$V".r}"
      if [[ "$REST" =~ ^[1-9][0-9]*$ ]] && (( REST > MAX_R )); then
        MAX_R=$REST
      fi
    fi
  done <<< "$TAGS"
  TAG="${V}.r$((MAX_R + 1))"
else
  [[ "$INPUT_TAG" == "$V".r* && "${INPUT_TAG#"$V".r}" =~ ^[1-9][0-9]*$ ]] \
    || { echo "Expected tag '$V.r<N>' (got '$INPUT_TAG')." >&2; exit 1; }
  TAG="$INPUT_TAG"
fi

if [ -z "$INPUT_EXP" ]; then
  MAX_EXP=0
  while IFS= read -r t; do
    if [[ "$t" == "${TAG}-exp."* ]]; then
      REST="${t#"${TAG}-exp."}"
      if [[ "$REST" =~ ^[1-9][0-9]*$ ]] && (( REST > MAX_EXP )); then
        MAX_EXP=$REST
      fi
    fi
  done <<< "$TAGS"
  EXP_NUM=$((MAX_EXP + 1))
else
  [[ "$INPUT_EXP" =~ ^[1-9][0-9]*$ ]] \
    || { echo "Expected positive integer exp_number (got '$INPUT_EXP')." >&2; exit 1; }
  EXP_NUM="$INPUT_EXP"
fi

printf 'tag=%s\nexp_tag=%s-exp.%s\n' "$TAG" "$TAG" "$EXP_NUM"
