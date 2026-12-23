#!/bin/bash
# download-client.sh — sourced by host-entrypoint.sh: downloads the Factorio game client.
#
# Usage:  source /scripts/download-client.sh
#         download_client_archive /tmp/archive.tar.xz <<< 'url = "https://..."'
#         install_client_archive /tmp/archive.tar.xz /opt/factorio-client clusterio:clusterio
#
# The URL carries the Factorio credentials. It is read from stdin as a curl config and handed
# to curl the same way (-K -), so it appears neither in the process list nor in the log.
#
# factorio.com limits addresses that keep sending requests, and a container that exits is
# started again by its restart policy, which sends the next one. So a refused download waits
# here instead of exiting at once.

CLIENT_DOWNLOAD_ATTEMPTS=30
CLIENT_DOWNLOAD_STOP='kill $(jobs -p) 2>/dev/null || true; echo "Stopped before the host started"; exit 143'

# Wait in a way `docker stop` can interrupt: bash runs a trap only between foreground commands.
client_download_wait() {
    sleep "$1" > /dev/null 2>&1 &
    wait $!
}

# A request that fails the same way each time: report it, wait an hour and exit.
client_download_refused() {
    echo "ERROR: factorio.com refused the game client download: $1" >&2
    echo "Correct it and recreate the container, or set SKIP_CLIENT=true to run this host without the game client. This container exits in 1 hour; it waits so that a restart does not repeat the request right away." >&2
    client_download_wait 3600
    exit 1
}

# Seconds to wait after the Nth 429 in a row, given the Retry-After header (may be empty).
client_download_limit_delay() {
    local count="$1" retry_after="$2" delay at
    if [[ "$retry_after" =~ ^[0-9]{1,9}$ ]]; then
        delay=$((10#$retry_after))
    elif [ -n "$retry_after" ] && at=$(date -d "$retry_after" +%s 2>/dev/null); then
        delay=$((at - $(date +%s)))
    elif [ "$count" -le 4 ]; then
        delay=$((300 << (count - 1)))   # 5, 10, 20, 40 minutes
    else
        delay=3600
    fi
    if [ "$delay" -lt 60 ]; then delay=60; fi
    if [ "$delay" -gt 86400 ]; then delay=86400; fi
    echo "$delay"
}

# Download to $1, resuming what an earlier attempt left there. Returns once the archive is
# complete, exits the script when it can't be downloaded.
download_client_archive() {
    local archive="$1" config answer rc status type range retry_after delay reason
    local attempt=0 limited=0
    config=$(cat)
    trap "$CLIENT_DOWNLOAD_STOP" TERM INT

    # A loop instead of curl --retry: --retry restarts a broken transfer from byte 0, which
    # can never finish a multi-GB download over a link that keeps dropping; -C - resumes it.
    while :; do
        rc=0
        answer=$(curl -fL -C - -o "$archive" -K - \
            -w '%{http_code}|%{content_type}|%header{content-range}|%header{retry-after}' <<< "$config") || rc=$?
        IFS='|' read -r status type range retry_after <<< "$answer"

        # A login page instead of the archive. With a partial archive curl exits 33 and keeps it.
        if [[ "$status" == 2?? && "$type" == text/html* ]]; then
            if [ "$rc" -eq 0 ]; then rm -f "$archive"; fi
            client_download_refused "it sent a web page instead of the archive. Check FACTORIO_USERNAME and FACTORIO_TOKEN."
        fi

        delay=5
        reason="curl exit ${rc}"
        case "$status" in
            416)
                # Nothing left to send: complete if the size matches, for example when the
                # container was stopped before unpacking it. curl may exit 0 either way.
                if [ -f "$archive" ] && [ "$range" = "bytes */$(stat -c %s "$archive")" ]; then
                    break
                fi
                rm -f "$archive"
                reason="HTTP 416, starting over"
                ;;
            429)
                limited=$((limited + 1))
                delay=$(client_download_limit_delay "$limited" "$retry_after")
                echo "factorio.com is limiting downloads from this address (HTTP 429). Trying again in $(((delay + 59) / 60)) minute(s). Restarting the container sends another request and may prolong the limit; set SKIP_CLIENT=true to run this host without the game client."
                client_download_wait "$delay"
                continue
                ;;
            401 | 403)
                client_download_refused "HTTP ${status}. Check FACTORIO_USERNAME and FACTORIO_TOKEN."
                ;;
            408 | 5??)
                delay=30
                reason="HTTP ${status}"
                ;;
            4??)
                client_download_refused "HTTP ${status}. Check FACTORIO_CLIENT_BUILD and FACTORIO_CLIENT_TAG."
                ;;
            *)
                if [ "$rc" -eq 0 ]; then break; fi
                # The server can't resume: discard the partial archive, or every attempt fails.
                if [ "$rc" -eq 33 ]; then rm -f "$archive"; fi
                ;;
        esac

        limited=0
        attempt=$((attempt + 1))
        if [ "$attempt" -ge "$CLIENT_DOWNLOAD_ATTEMPTS" ]; then
            echo "ERROR: game client download failed after ${attempt} attempts (last: ${reason})" >&2
            exit 1
        fi
        echo "Game client download interrupted (${reason}, attempt ${attempt}/${CLIENT_DOWNLOAD_ATTEMPTS}) — resuming..."
        client_download_wait "$delay"
    done
    trap - TERM INT
}

# Unpack archive $1 into directory $2 as owner $3 and remove the archive. Exits the script when
# it can't be unpacked. The client counts as installed once bin/ is there, so everything is
# unpacked next to its place and bin/ is moved last: a host stopped halfway starts over.
install_client_archive() {
    local archive="$1" target="$2" owner="$3" staging="$2/.unpacking" entry
    trap "$CLIENT_DOWNLOAD_STOP" TERM INT
    rm -rf "$staging"
    mkdir -p "$staging"

    # In the background for `docker stop`, see client_download_wait.
    tar -xJf "$archive" -C "$staging" --strip-components=1 &
    if ! wait $!; then
        rm -rf "$staging"
        xz -tq "$archive" 2>/dev/null &
        if wait $!; then
            echo "ERROR: the game client could not be unpacked into $target. The archive is intact and is kept; check the free disk space." >&2
        else
            rm -f "$archive"
            echo "ERROR: the game client archive is damaged and was removed. The next start downloads it again." >&2
        fi
        echo "Restart the container to try again, or set SKIP_CLIENT=true and recreate it to run this host without the game client. This container exits in 1 hour; it waits so that its restart policy does not repeat the request right away." >&2
        client_download_wait 3600
        exit 1
    fi

    chown -R "$owner" "$staging"
    while IFS= read -r -d '' entry; do
        rm -rf "${target:?}/${entry##*/}"
        mv "$entry" "$target/"
    done < <(find "$staging" -mindepth 1 -maxdepth 1 ! -name bin -print0)
    rm -rf "${target:?}/bin"
    mv "$staging/bin" "$target/"
    rm -rf "$staging" "$archive"
    chown "$owner" "$target"
    trap - TERM INT
}
