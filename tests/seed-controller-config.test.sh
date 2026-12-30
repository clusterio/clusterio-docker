#!/usr/bin/env bash
# Regression tests for scripts/seed-controller-config.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

BIN_DIR="$TMP_DIR/bin"
mkdir -p "$BIN_DIR"
CALLS_LOG="$TMP_DIR/ctl-calls.log"
: > "$CALLS_LOG"

cat > "$BIN_DIR/gosu" <<'EOF'
#!/usr/bin/env bash
shift
exec "$@"
EOF
chmod +x "$BIN_DIR/gosu"

cat > "$BIN_DIR/fake-controller" <<EOF
#!/usr/bin/env bash
# Args: --log-level error config set <field> <value> --config <path>
if [ "\$5" = "bad_plugin.invalid_value" ]; then
  echo "Rejected value \$6" >&2
  exit 0
fi
if [ "\$5" = "bad_plugin.unknown_field" ]; then
  echo "Unknown field bad_plugin.unknown_field" >&2
  exit 1
fi
printf '%s=%s\n' "\$5" "\$6" >> "$CALLS_LOG"
EOF
chmod +x "$BIN_DIR/fake-controller"

export PATH="$BIN_DIR:$PATH"
export CLUSTERIO_CONTROLLER_BIN="$BIN_DIR/fake-controller"
export CONTROLLER_CONFIG_PARSER="$REPO_ROOT/scripts/controller-config.cjs"

SEED_DIR="$TMP_DIR/seed-controller"
mkdir -p "$SEED_DIR/plugins"
cat > "$SEED_DIR/plugins/chat_relay.json" <<'EOF'
{
  "chat_relay.load_plugin": true,
  "chat_relay.discord_token": "${SUPER_SECRET_TOKEN}",
  "chat_relay.channel_routing": {"main": "12345"}
}
EOF
cat > "$SEED_DIR/plugins/ignored.example.json" <<'EOF'
{"ignored.field": true}
EOF

# 1. Applies all fields and NEVER prints the secret value to stdout/stderr
OUTPUT=$(SUPER_SECRET_TOKEN="do-not-leak-999" bash "$REPO_ROOT/scripts/seed-controller-config.sh" "$SEED_DIR" "$TMP_DIR/config-controller.json" 2>&1)
if printf '%s' "$OUTPUT" | grep -q "do-not-leak-999"; then
  echo "FAIL: secret value leaked into output!" >&2
  exit 1
fi
grep -q '^chat_relay.load_plugin=true$' "$CALLS_LOG" || { echo "FAIL: missing load_plugin call" >&2; exit 1; }
grep -q '^chat_relay.discord_token=do-not-leak-999$' "$CALLS_LOG" || { echo "FAIL: missing token call" >&2; exit 1; }
grep -q '^chat_relay.channel_routing={"main":"12345"}$' "$CALLS_LOG" || { echo "FAIL: missing object call" >&2; exit 1; }
if grep -q 'ignored.field' "$CALLS_LOG"; then
  echo "FAIL: example file should have been skipped" >&2
  exit 1
fi

# 2. Missing env var fails loudly
if bash "$REPO_ROOT/scripts/seed-controller-config.sh" "$SEED_DIR" "$TMP_DIR/config-controller.json" >/dev/null 2>&1; then
  echo "FAIL: missing env var should fail" >&2
  exit 1
fi

# 3. Rejected Clusterio field fails loudly
cat > "$SEED_DIR/plugins/bad.json" <<'EOF'
{"bad_plugin.unknown_field": true}
EOF
if SUPER_SECRET_TOKEN="x" bash "$REPO_ROOT/scripts/seed-controller-config.sh" "$SEED_DIR" "$TMP_DIR/config-controller.json" >/dev/null 2>&1; then
  echo "FAIL: rejected Clusterio config field should fail" >&2
  exit 1
fi

# 4. The pinned CLI can log a rejection and exit zero. Keep the value private.
cat > "$SEED_DIR/plugins/bad.json" <<'EOF'
{"bad_plugin.invalid_value":"${SUPER_SECRET_TOKEN}"}
EOF
if OUTPUT=$(SUPER_SECRET_TOKEN="do-not-leak-999" bash "$REPO_ROOT/scripts/seed-controller-config.sh" "$SEED_DIR" "$TMP_DIR/config-controller.json" 2>&1); then
  echo "FAIL: a logged rejection with exit zero should stop startup" >&2
  exit 1
fi
[[ "$OUTPUT" == *bad_plugin.invalid_value* && "$OUTPUT" != *do-not-leak-999* ]] || exit 1

echo "PASS: seed-controller-config.test.sh"
