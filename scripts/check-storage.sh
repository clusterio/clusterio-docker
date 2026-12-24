#!/bin/bash
# Sourced by both entrypoints before the first Clusterio command. Restoring a
# tar into a root-started container can leave even today's log owned by root.
storage_writable() {
  local problem
  # Check as the server user. A writable directory alone doesn't guarantee
  # append access to an existing file. Do not follow links into other trees.
  problem=$(gosu clusterio find "$@" \
    \( -type l -o ! -readable -o ! -writable -o \( -type d ! -executable \) \) \
    -print -quit) && [ -z "$problem" ]
}

check_storage() {
  local dir="$1" depth="$2" pattern="$3"
  local paths=("$dir" -xdev -maxdepth "$depth" '(' -type d -o -name "$pattern")
  # A substituted log directory would hide all its children from find.
  if [ "$dir" = /clusterio/logs ]; then
    paths+=(-o -type l)
  fi
  paths+=(')')
  if [ -d "$dir" ] && [ ! -L "$dir" ]; then
    storage_writable "${paths[@]}" && return 0
    # Only repair root-owned directories and single-link files. Never take
    # ownership of another user's files or change modes on a bind mount.
    echo "Checking restored root-owned paths under $dir..."
    if find "${paths[@]}" -uid 0 -gid 0 \
         \( -type d -o \( -type f -links 1 \) \) \
         -exec chown -h --from=0:0 clusterio:clusterio -- {} + &&
       storage_writable "${paths[@]}"; then
      return 0
    fi
  fi
  echo "ERROR: Clusterio cannot write to $dir or its contents. Check the mount is read-write and grant uid $(id -u clusterio) access to the directory and existing files." >&2
  return 1
}

check_storage /clusterio/logs 2 '*.log'
check_storage /clusterio/mods 1 'mod-info-cache.json'
