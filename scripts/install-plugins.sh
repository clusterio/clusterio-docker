#!/bin/bash
# install-plugins.sh
# Shared helper: installs external plugins if mounted, and the npm plugins named in
# CLUSTERIO_NPM_PLUGINS.
# Usage: source /path/to/install-plugins.sh
#        install_external_plugins "/clusterio/external_plugins"
#        install_npm_plugins
#
# EXTERNAL_PLUGINS_INSTALL_MODE controls how mounted plugins under external_plugins/
# are handled on startup:
#   always (default) — chown and run `npm install --omit=dev --workspaces=false` on every start.
#   auto             — skip npm install when package.json (+ package-lock.json) is unchanged
#                      since the last successful install (hash stored under DATA_DIR, never in
#                      the bind mount). Ideal for local bind-mounted plugin development.
#   skip             — never chown or run npm install (supports read-only `:ro` bind mounts
#                      where the developer builds and installs dependencies on the host).
# All modes ALWAYS check and guard against duplicate `node_modules/@clusterio` copies.

_external_plugin_manifest_hash() {
  local plugin="$1"
  local files=("${plugin}package.json")
  if [ -f "${plugin}package-lock.json" ]; then
    files+=("${plugin}package-lock.json")
  fi
  cat "${files[@]}" | sha256sum | awk '{print $1}'
}

_external_plugin_has_dependencies() {
  local plugin="$1"
  node -e '
    const fs = require("fs");
    const pkg = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    const deps = pkg && pkg.dependencies && Object.keys(pkg.dependencies).length > 0;
    process.exit(deps ? 0 : 1);
  ' "${plugin}package.json" 2>/dev/null
}

_guard_duplicate_clusterio() {
  local plugin="$1"
  local plugin_name="$2"
  # Remove any @clusterio packages that npm may have installed locally.
  # Plugins declare @clusterio/* as peerDependencies, but npm v7+ can
  # lock and install them into the plugin's own node_modules. This creates
  # duplicate singletons (e.g. two copies of @clusterio/lib) — the plugin
  # registers permissions/events in its copy while the controller reads
  # from the monorepo copy, causing "permission not found" errors.
  # Removing them forces Node.js to resolve upward to the shared copies.
  if [ -d "${plugin}node_modules/@clusterio" ]; then
    echo "    Removing local @clusterio packages from '$plugin_name' (using shared copies)"
    if ! rm -rf "${plugin}node_modules/@clusterio" 2>/dev/null; then
      echo "    ERROR: plugin '$plugin_name' has a duplicate node_modules/@clusterio directory on a read-only mount. Remove it on the host before starting Clusterio." >&2
      return 1
    fi
  fi
  return 0
}

install_external_plugins() {
  local plugins_dir="$1"
  local mode="${EXTERNAL_PLUGINS_INSTALL_MODE:-always}"
  local hash_dir="${EXTERNAL_PLUGINS_HASH_DIR:-${DATA_DIR:-/clusterio/data}/.external-plugin-hashes}"

  case "$mode" in
    always|auto|skip) ;;
    *)
      echo "ERROR: EXTERNAL_PLUGINS_INSTALL_MODE must be 'always', 'auto', or 'skip', got '$mode'" >&2
      return 1
      ;;
  esac

  if [ ! -d "$plugins_dir" ] || [ -z "$(ls -A "$plugins_dir" 2>/dev/null)" ]; then
    return 0
  fi

  echo "External plugins detected (mode=$mode)..."
  if [ "$mode" = "always" ]; then
    chown -R clusterio:clusterio "$plugins_dir"
  fi

  local guard_rc=0
  for plugin in "$plugins_dir"/*/; do
    if [ -f "${plugin}package.json" ]; then
      local plugin_name
      plugin_name=$(basename "$plugin")

      if [ "$mode" = "skip" ]; then
        echo "  Using pre-installed plugin: $plugin_name (skipping npm install)"
        _guard_duplicate_clusterio "$plugin" "$plugin_name" || guard_rc=1
        continue
      fi

      local manifest_hash=""
      local hash_file=""
      if [ "$mode" = "auto" ]; then
        manifest_hash=$(_external_plugin_manifest_hash "$plugin")
        hash_file="$hash_dir/${plugin_name}.sha256"
        if [ -f "$hash_file" ] && [ "$(cat "$hash_file" 2>/dev/null)" = "$manifest_hash" ]; then
          if [ -d "${plugin}node_modules" ] || ! _external_plugin_has_dependencies "$plugin"; then
            echo "  Plugin '$plugin_name' dependencies unchanged (skipping npm install)"
            _guard_duplicate_clusterio "$plugin" "$plugin_name" || guard_rc=1
            continue
          fi
        fi
        chown -R clusterio:clusterio "$plugin" 2>/dev/null || true
      fi

      echo "  Installing plugin: $plugin_name"
      # Surface install/build failures instead of swallowing them. This used to be
      # `... 2>/dev/null || true`, which hid npm and `prepare`/webpack errors entirely — a plugin
      # could ship a broken or stale bundle while the container still reported healthy (issue #5).
      # Keep going on failure so one bad plugin doesn't block the others, but emit a clear,
      # greppable warning so the failure is discoverable in `docker logs`.
      #
      # --workspaces=false is load-bearing on custom-target images: /clusterio is the pnpm
      # monorepo whose root package.json declares external_plugins/* as a workspace, so a
      # bare npm install here operates on the WHOLE monorepo and dies on pnpm's "catalog:"
      # protocol (EUNSUPPORTEDPROTOCOL) — every external-plugin install silently failed.
      # Harmless on the release target (no workspaces field). Caught by the ci_fixture test.
      #
      # The warning states only what is known here: npm exited non-zero. That happens when a
      # dependency cannot be installed and also when one of the plugin's own lifecycle scripts
      # (`prepare`, `install`) fails, and a plugin mounted with its built files loads in the
      # second case. Building a mounted plugin here is not supported.
      local rc=0
      (cd "$plugin" && gosu clusterio npm install --omit=dev --workspaces=false) || rc=$?
      if [ "$rc" -ne 0 ]; then
        echo "  WARNING: npm install failed for plugin '$plugin_name' (exit $rc; npm's output is above). The plugin stays mounted as it is and loads only if its directory already holds what it needs." >&2
      elif [ "$mode" = "auto" ] && [ -n "$manifest_hash" ]; then
        # npm may create or update package-lock.json during this install.
        manifest_hash=$(_external_plugin_manifest_hash "$plugin")
        mkdir -p "$hash_dir"
        printf '%s\n' "$manifest_hash" > "$hash_file"
      fi

      _guard_duplicate_clusterio "$plugin" "$plugin_name" || guard_rc=1
    fi
  done

  return "$guard_rc"
}

# Installs the plugins named in CLUSTERIO_NPM_PLUGINS from the npm registry. Fatal (the caller
# runs under `set -e`): Clusterio is not started without a plugin it was told to run.
install_npm_plugins() {
  [ -n "${CLUSTERIO_NPM_PLUGINS:-}" ] || return 0
  gosu clusterio node /scripts/install-npm-plugins.cjs "$CLUSTERIO_NPM_PLUGINS"
}
