#!/bin/bash
# download-client.sh
# Sourced by host-entrypoint.sh: downloads the Factorio game client archive.
# Usage: source /path/to/download-client.sh
#        download_client <archive>
# Reads FACTORIO_USERNAME, FACTORIO_TOKEN, FACTORIO_CLIENT_TAG and FACTORIO_CLIENT_BUILD.

download_client() {
  local archive="$1" rc code dropped=0 pause=60
  while :; do
    rc=0
    # The credentialed URL goes in as curl's config on stdin (-K -), so the Factorio token does
    # not appear in the process list. An explicit resume loop instead of curl --retry: --retry
    # restarts a broken transfer from byte 0, which can never finish a multi-GB download over a
    # link that keeps dropping; -C - resumes from the partial file.
    code=$(curl -fL -C - -o "$archive" -w '%{http_code}' -K - <<EOC
url = "https://factorio.com/get-download/${FACTORIO_CLIENT_TAG}/${FACTORIO_CLIENT_BUILD}/linux64?username=${FACTORIO_USERNAME}&token=${FACTORIO_TOKEN}"
EOC
    ) || rc=$?
    if [ "$rc" -eq 0 ]; then return 0; fi

    # An HTTP error is a refusal, not a dropped connection. Asking again within seconds keeps a
    # rate limit going, and so does exiting: a restart policy starts the container again and
    # its first act is another request. So wait here, longer each time, for as long as it takes.
    if [ "$rc" -eq 22 ]; then
      case "$code" in
      408|429|5??)
        echo "WARNING: factorio.com refused the game client download for now (HTTP ${code}) — trying again in ${pause}s. SKIP_CLIENT=true starts this host without the game client." >&2 ;;
      *)
        pause=900
        echo "ERROR: factorio.com refused the game client download (HTTP ${code}). Check FACTORIO_USERNAME, FACTORIO_TOKEN, FACTORIO_CLIENT_TAG and FACTORIO_CLIENT_BUILD, then recreate this container; SKIP_CLIENT=true starts this host without the game client. Trying again in ${pause}s." >&2 ;;
      esac
      # In the background, so the caller's SIGTERM trap can end the wait.
      sleep "$pause" & wait "$!"
      pause=$((pause * 2 > 900 ? 900 : pause * 2))
      continue
    fi

    pause=60
    dropped=$((dropped + 1))
    if [ "$dropped" -ge 30 ]; then
      echo "ERROR: game client download failed after ${dropped} resume attempts (last curl exit ${rc})" >&2
      return 1
    fi
    # curl exit 33 = server refused the range request: discard the partial so the next attempt
    # starts clean instead of failing 33 forever.
    if [ "$rc" -eq 33 ]; then rm -f "$archive"; fi
    echo "Game client download interrupted (curl exit ${rc}, attempt ${dropped}/30) — resuming..."
    sleep 5
  done
}
