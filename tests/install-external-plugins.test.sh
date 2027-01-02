#!/usr/bin/env bash
# Regression tests for scripts/install-plugins.sh (EXTERNAL_PLUGINS_INSTALL_MODE + duplicate @clusterio guard)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Stub gosu, chown, and npm so tests run unprivileged and offline
BIN_DIR="$TMP_DIR/bin"
mkdir -p "$BIN_DIR"
NPM_LOG="$TMP_DIR/npm-calls.log"
CHOWN_LOG="$TMP_DIR/chown-calls.log"
: > "$NPM_LOG"
: > "$CHOWN_LOG"

cat > "$BIN_DIR/gosu" <<'EOF'
#!/usr/bin/env bash
shift # drop user arg
exec "$@"
EOF
chmod +x "$BIN_DIR/gosu"

cat > "$BIN_DIR/chown" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CHOWN_LOG"
EOF
chmod +x "$BIN_DIR/chown"

cat > "$BIN_DIR/npm" <<EOF
#!/usr/bin/env bash
echo "\$PWD|\$*" >> "$NPM_LOG"
mkdir -p "\$PWD/node_modules/@clusterio/lib"
# Like npm on a fresh checkout, create a lockfile on the first install.
echo '{"lockfileVersion":3}' > "\$PWD/package-lock.json"
EOF
chmod +x "$BIN_DIR/npm"

export PATH="$BIN_DIR:$PATH"
source "$REPO_ROOT/scripts/install-plugins.sh"

PLUGINS_DIR="$TMP_DIR/external_plugins"
HASH_DIR="$TMP_DIR/hashes"
mkdir -p "$PLUGINS_DIR/demo_plugin"
cat > "$PLUGINS_DIR/demo_plugin/package.json" <<'EOF'
{"name":"demo_plugin","version":"1.0.0","dependencies":{"left-pad":"1.0.0"}}
EOF

# 1. Invalid mode is rejected
if EXTERNAL_PLUGINS_INSTALL_MODE=bogus install_external_plugins "$PLUGINS_DIR" 2>/dev/null; then
  echo "FAIL: invalid mode should fail" >&2
  exit 1
fi

# 2. auto mode: cold start runs npm install, removes duplicate @clusterio, writes hash outside bind mount
EXTERNAL_PLUGINS_INSTALL_MODE=auto EXTERNAL_PLUGINS_HASH_DIR="$HASH_DIR" install_external_plugins "$PLUGINS_DIR"
[ "$(wc -l < "$NPM_LOG")" -eq 1 ] || { echo "FAIL: expected 1 npm call on cold auto start" >&2; exit 1; }
[ ! -d "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio" ] || { echo "FAIL: duplicate @clusterio was not removed" >&2; exit 1; }
[ -f "$HASH_DIR/demo_plugin.sha256" ] || { echo "FAIL: hash file not written to HASH_DIR" >&2; exit 1; }
[ ! -e "$PLUGINS_DIR/demo_plugin/.sha256" ] || { echo "FAIL: bind mount should not be polluted" >&2; exit 1; }

# 3. auto mode: warm restart with unchanged package.json skips npm install AND still removes duplicate @clusterio
mkdir -p "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio/lib"
EXTERNAL_PLUGINS_INSTALL_MODE=auto EXTERNAL_PLUGINS_HASH_DIR="$HASH_DIR" install_external_plugins "$PLUGINS_DIR"
[ "$(wc -l < "$NPM_LOG")" -eq 1 ] || { echo "FAIL: expected npm install to be skipped on warm auto restart" >&2; exit 1; }
[ ! -d "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio" ] || { echo "FAIL: duplicate @clusterio not removed on warm auto restart" >&2; exit 1; }

# 4. auto mode: editing package.json triggers a fresh npm install
cat > "$PLUGINS_DIR/demo_plugin/package.json" <<'EOF'
{"name":"demo_plugin","version":"1.0.1","dependencies":{"left-pad":"1.0.0"}}
EOF
EXTERNAL_PLUGINS_INSTALL_MODE=auto EXTERNAL_PLUGINS_HASH_DIR="$HASH_DIR" install_external_plugins "$PLUGINS_DIR"
[ "$(wc -l < "$NPM_LOG")" -eq 2 ] || { echo "FAIL: expected npm install after package.json change" >&2; exit 1; }

# 5. skip mode: never calls chown or npm, still removes duplicate @clusterio
: > "$CHOWN_LOG"
mkdir -p "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio/lib"
EXTERNAL_PLUGINS_INSTALL_MODE=skip install_external_plugins "$PLUGINS_DIR"
[ "$(wc -l < "$NPM_LOG")" -eq 2 ] || { echo "FAIL: skip mode must not call npm" >&2; exit 1; }
[ "$(wc -l < "$CHOWN_LOG")" -eq 0 ] || { echo "FAIL: skip mode must not call chown" >&2; exit 1; }
[ ! -d "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio" ] || { echo "FAIL: skip mode must still remove duplicate @clusterio" >&2; exit 1; }

# 6. The default and explicit always mode install even with a warm auto cache.
unset EXTERNAL_PLUGINS_INSTALL_MODE
: > "$NPM_LOG"
EXTERNAL_PLUGINS_HASH_DIR="$HASH_DIR" install_external_plugins "$PLUGINS_DIR"
[ "$(wc -l < "$NPM_LOG")" -eq 1 ] || { echo "FAIL: default mode skipped npm" >&2; exit 1; }
[ ! -d "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio" ] || { echo "FAIL: default mode left duplicates" >&2; exit 1; }
EXTERNAL_PLUGINS_INSTALL_MODE=always EXTERNAL_PLUGINS_HASH_DIR="$HASH_DIR" install_external_plugins "$PLUGINS_DIR"
[ "$(wc -l < "$NPM_LOG")" -eq 2 ] || { echo "FAIL: always mode skipped npm on restart" >&2; exit 1; }
[ "$(wc -l < "$CHOWN_LOG")" -eq 2 ] || { echo "FAIL: expected chown on both starts" >&2; exit 1; }
[ ! -d "$PLUGINS_DIR/demo_plugin/node_modules/@clusterio" ] || { echo "FAIL: always mode left duplicates" >&2; exit 1; }

echo "PASS: install-external-plugins.test.sh"
