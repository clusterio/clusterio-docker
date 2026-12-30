#!/usr/bin/env bash
# Gives verified images a new tag by digest, without building anything.
# Run by .github/workflows/promote-release.yml after each approval.
#
#   pin-main-images.sh <experimental-pin> <commit sha> <image>...
#   pin-main-images.sh --from <experimental-pin> <production-pin> <commit sha> <image>...
#   pin-main-images.sh --promote-experimental <pin-tag> <commit sha> <image>...
#   pin-main-images.sh --promote-stable       <pin-tag> <commit sha> <image>...
#   pin-main-images.sh --promote-latest       <pin-tag> <commit sha> <image>...
#   pin-main-images.sh --promote-version      <pin-tag> <commit sha> <image>...
#
# Pinning reads from :main (or --from <source-tag>, e.g. an immutable experimental pin
# so production promotion stays immune to :main advancing during soak).
# Promotion reads an immutable pin and moves the target channel alias (:experimental,
# :stable, :latest, or :<CLUSTERIO_VERSION>) by digest.
#
# For every <image>, <image>:<source> must have been built from <commit sha> (its
# org.opencontainers.image.revision label). Nothing is tagged unless that holds for all of
# them. Each is then tagged <image>:<target> by digest, and the new tag is read back: it must
# name the same digest. An immutable pin tag that already names another image is refused.
set -euo pipefail

mode=pin
SOURCE_TAG=main
while [ "$#" -gt 0 ]; do
  case "$1" in
    --from)
      [ "$#" -ge 2 ] || { echo "::error::--from requires a source tag." >&2; exit 2; }
      SOURCE_TAG=$2; shift 2;;
    --promote-experimental) mode=experimental; shift;;
    --promote-stable)       mode=stable; shift;;
    --promote-latest)       mode=latest; shift;;
    --promote-version)      mode=version; shift;;
    --) shift; break;;
    -*) echo "::error::Unknown option '$1'." >&2; exit 2;;
    *) break;;
  esac
done

[ "$#" -ge 3 ] || {
  echo "usage: pin-main-images.sh [--from <source-tag>|--promote-experimental|--promote-stable|--promote-latest|--promote-version] <tag> <commit sha> <image>..." >&2
  exit 2
}
TAG=$1 COMMIT=$2; shift 2

# Accept stable revision pins (2.1.2.r8) and prerelease/experimental pins
# (2.1.2-alpha.1.r1 or 2.1.2.r8-exp.1).
is_pin_tag() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.-]+)?\.r[1-9][0-9]*(-exp\.[1-9][0-9]*)?$ ]]
}
is_stable_pin() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.r[1-9][0-9]*$ ]]
}

is_pin_tag "$TAG" || {
  echo "::error::Expected a Clusterio revision pin." >&2; exit 2;
}

promote=false
case "$mode" in
  pin)
    if is_stable_pin "$TAG"; then
      attempt=${SOURCE_TAG#"$TAG"-exp.}
      if [[ "$SOURCE_TAG" != "$TAG-exp.$attempt" || ! "$attempt" =~ ^[1-9][0-9]*$ ]]; then
        echo "::error::Production pin $TAG requires --from $TAG-exp.<N>." >&2
        exit 2
      fi
    elif [[ "$SOURCE_TAG" != main ]]; then
      echo "::error::An experimental pin must come from main." >&2
      exit 2
    fi
    ;;
  experimental)
    promote=true
    SOURCE_TAG=$TAG
    TAG=experimental
    ;;
  stable)
    is_stable_pin "$TAG" || {
      echo "::error::A prerelease cannot become stable." >&2; exit 2;
    }
    promote=true
    SOURCE_TAG=$TAG
    TAG=stable
    ;;
  latest)
    is_stable_pin "$TAG" || {
      echo "::error::A prerelease cannot become latest." >&2; exit 2;
    }
    promote=true
    SOURCE_TAG=$TAG
    TAG=latest
    ;;
  version)
    is_stable_pin "$TAG" || {
      echo "::error::A prerelease cannot move the Clusterio version alias." >&2; exit 2;
    }
    promote=true
    SOURCE_TAG=$TAG
    TAG=${TAG%.r*}
    ;;
esac

ERRORS=$(mktemp)
trap 'rm -f "$ERRORS"' EXIT

digest_of() { docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}'; }
revision_of() { docker buildx imagetools inspect "$1" --format '{{index .Image.Config.Labels "org.opencontainers.image.revision"}}'; }

# The source tag is resolved to a digest once; everything after reads and tags that digest.
# This first pass only reads. Every refusal is found here, before anything is tagged.
declare -a DIGESTS=() EXISTING=()
failed=0
for image in "$@"; do
  digest=$(digest_of "$image:$SOURCE_TAG") \
    || { echo "::error::Could not read $image:$SOURCE_TAG from the registry." >&2; exit 1; }
  case "$digest" in
    sha256:*) ;;
    *) echo "::error::$image:$SOURCE_TAG has no usable digest ('$digest')." >&2; exit 1;;
  esac
  revision=$(revision_of "$image@$digest") \
    || { echo "::error::Could not read the labels of $image@$digest." >&2; exit 1; }
  if [ "$revision" != "$COMMIT" ]; then
    echo "::error::$image:$SOURCE_TAG was built from commit '${revision:-unknown}', not from $COMMIT. Check the source tag and its publication run." >&2
    failed=1
  fi
  # Only the registry's "not found" means the pin tag is free. Any other failure to read
  # it stops the run: an existing pin must not be replaced because it could not be read.
  if ! existing=$(digest_of "$image:$TAG" 2>"$ERRORS"); then
    if grep -qi "not found" "$ERRORS"; then
      existing=
    else
      cat "$ERRORS" >&2
      echo "::error::Could not tell whether $image:$TAG already exists." >&2
      exit 1
    fi
  fi
  if ! $promote && [ -n "$existing" ] && [ "$existing" != "$digest" ]; then
    echo "::error::$image:$TAG already names $existing. A pin is immutable: use the next .rN." >&2
    failed=1
  fi
  DIGESTS+=("$digest"); EXISTING+=("$existing")
done
[ "$failed" -eq 0 ] || exit 1

i=0
for image in "$@"; do
  digest=${DIGESTS[$i]} existing=${EXISTING[$i]}; i=$((i + 1))
  if [ "$existing" = "$digest" ]; then
    echo "$image:$TAG already names $digest"
    continue
  fi
  # --prefer-index=false makes this a copy of the manifest. Without it buildx wraps a
  # single image in a new index, and the tag would name a digest `main` never published.
  docker buildx imagetools create --prefer-index=false --tag "$image:$TAG" "$image@$digest" >&2 \
    || { echo "::error::Failed to promote $image@$digest to $image:$TAG." >&2; exit 1; }
  pinned=$(digest_of "$image:$TAG")
  [ "$pinned" = "$digest" ] \
    || { echo "::error::$image:$TAG names $pinned after tagging; expected $digest." >&2; exit 1; }
  echo "$image:$TAG is $digest (commit $COMMIT, published from :$SOURCE_TAG)"
done
