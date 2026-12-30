# Sourced by both entrypoints. Docker doesn't expose the tag used to pull an
# image. Compose passes it in, and standalone deployments can do the same.
# Update this exact game version when preparing a new production default.
STABLE_FACTORIO_VERSION=2.1.28
if [ -z "${FACTORIO_VERSION:-}" ]; then
    case "${CLUSTERIO_IMAGE_TAG:-}" in
        main|edge|experimental|*-exp.*) FACTORIO_VERSION=latest ;;
        latest|stable|[0-9]*.r[0-9]*) FACTORIO_VERSION="$STABLE_FACTORIO_VERSION" ;;
        *) FACTORIO_VERSION=stable ;;
    esac
fi
export FACTORIO_VERSION
