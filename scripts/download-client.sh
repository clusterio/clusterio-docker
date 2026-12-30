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

    if [ -n "${4:-}" ] && ! client_matches "$staging" "$4" "$5"; then
        rm -rf "$staging" "$archive"
        echo "ERROR: downloaded game client does not contain the requested Factorio $4 ($5). Cached versions are unchanged." >&2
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

# Use the same version source as Clusterio. Resolve a moving channel before
# downloading so a resumed archive can never mix two releases.
client_release() {
    local channel="$1" build="$2"
    if [ "$channel" = latest ]; then channel=experimental; fi
    curl -fsS --max-time 15 https://factorio.com/api/latest-releases |
        node -e '
            try {
                const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
                const version = data[process.argv[1]]?.[process.argv[2]];
                if (typeof version !== "string" || !/^\d+\.\d+\.\d+$/.test(version)) process.exit(1);
                console.log(version);
            } catch { process.exit(1); }
        ' "$channel" "$build"
}

# Clusterio reads the first Version line in the changelog, too.
client_version() {
    [ -x "$1/bin/x64/factorio" ] && [ -f "$1/data/changelog.txt" ] || return 1
    awk -F: 'tolower($1) == "version" { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$1/data/changelog.txt"
}

client_matches() {
    local installed=alpha
    if [ -f "$1/data/space-age/info.json" ]; then installed=expansion; fi
    [ "$installed" = "$3" ] && [ "$(client_version "$1")" = "$2" ]
}

# Preserve direct installs from previous images. New clients go alongside
# them, never over a working copy. A pinned instance can still use its binary.
select_client() {
    local volume="$1" image="$2" index="$3"
    local tag="${FACTORIO_CLIENT_TAG:-${FACTORIO_VERSION:-stable}}" build="${FACTORIO_CLIENT_BUILD:-expansion}"
    local direct="" version target archive dir lock wanted=""
    local -A clients=()
    CLIENT_DIR=""
    case "$build" in
        alpha|expansion) ;;
        *) echo "ERROR: FACTORIO_CLIENT_BUILD must be alpha or expansion" >&2; return 1 ;;
    esac
    local cache="$volume/versions/$build"
    if [ -x "$volume/bin/x64/factorio" ]; then direct="$volume"
    elif [ -x "$image/bin/x64/factorio" ]; then direct="$image"
    fi
    if [ -n "$direct" ]; then
        version=$(client_version "$direct") || version=""
        if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then clients[$version]="$direct"; fi
        CLIENT_DIR="$direct"
    fi
    for dir in "$cache"/*; do
        version=${dir##*/}
        [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
        if client_matches "$dir" "$version" "$build"; then clients[$version]="$dir"; fi
    done

    if [ -n "$FACTORIO_USERNAME" ] && [ -n "$FACTORIO_TOKEN" ]; then
        if [[ "$tag" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            wanted="$tag"
        elif [[ "$tag" = stable || "$tag" = experimental || "$tag" = latest ]]; then
            if ! wanted=$(client_release "$tag" "$build"); then
                wanted=""
                if [ -z "$direct" ] && [ "${#clients[@]}" -eq 0 ]; then
                    echo "ERROR: cannot resolve Factorio $tag and no client is cached. Check access to factorio.com or pin FACTORIO_CLIENT_TAG." >&2
                    return 1
                fi
                echo "WARNING: cannot resolve Factorio $tag. Keeping cached clients. An instance requiring a missing version cannot start." >&2
            fi
        else
            echo "ERROR: FACTORIO_CLIENT_TAG must be stable, experimental, latest or X.Y.Z" >&2
            return 1
        fi
    elif [ -n "$direct" ] || [ "${#clients[@]}" -gt 0 ]; then
        echo "Using cached Factorio clients without checking for updates. Supply Factorio credentials to refresh them."
    fi

    if [ -n "$wanted" ]; then
        target="$cache/$wanted"
        if [ -z "${clients[$wanted]:-}" ] || ! client_matches "${clients[$wanted]}" "$wanted" "$build"; then
            mkdir -p "$cache"
            # Another host sharing this volume may have finished while we waited.
            exec {lock}<"$cache"
            flock "$lock"
            if ! client_matches "$target" "$wanted" "$build"; then
                echo "Downloading Factorio game client (build=$build, version=$wanted)..."
                archive="${TMPDIR:-/tmp}/factorio-$build-$wanted.tar.xz"
                download_client_archive "$archive" <<EOF
url = "https://factorio.com/get-download/$wanted/$build/linux64?username=${FACTORIO_USERNAME}&token=${FACTORIO_TOKEN}"
EOF
                install_client_archive "$archive" "$target" clusterio:clusterio "$wanted" "$build"
            fi
            exec {lock}<&-
            clients[$wanted]="$target"
        fi
    fi

    # A direct install hides every sibling from Clusterio. When several
    # versions exist, expose only complete clients in a per-container index.
    if [ "${#clients[@]}" -eq 1 ]; then
        CLIENT_DIR="${clients[*]}"
    elif [ "${#clients[@]}" -gt 1 ]; then
        mkdir -p "$index"
        find "$index" -maxdepth 1 -type l -delete
        for version in "${!clients[@]}"; do
            ln -s "${clients[$version]}" "$index/$version"
        done
        CLIENT_DIR="$index"
    fi
}
