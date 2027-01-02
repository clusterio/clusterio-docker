#!/usr/bin/env bash
# Wait for a literal message, optionally scoped to a game and a Docker timestamp.
# Replay existing lines first so even a fast startup cannot outrun the listener.
set -euo pipefail
seconds=$1 container=$2 message=$3 game=${4:-}
since=()
if [[ -n ${5:-} ]]; then since=(--since "$5"); fi
exec 3< <(exec docker logs --follow "${since[@]}" "$container" 2>&1)
pid=$!
# Close the reader first so a follower blocked writing replayed logs can exit.
trap 'exec 3<&-; kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true' EXIT
deadline=$((SECONDS + seconds))
while (( SECONDS < deadline )) && IFS= read -r -t "$((deadline - SECONDS))" line <&3; do
  if [[ "$line" == *"$message"* && ( -z "$game" || "$line" == *"\"instance_name\":\"$game\""* ) ]]; then
    exit 0
  fi
done
echo "Did not see '$message' in $container logs${game:+ for $game}" >&2
exit 1
