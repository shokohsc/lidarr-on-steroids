#!/usr/bin/env bash
# Rootless supervisor for lidarr-on-steroids.
#
# Starts Deemix and Lidarr as the current (non-root) user and keeps them alive.
# Every writable path is expected to be a mounted volume, so the container can
# run with a read-only root filesystem.
set -uo pipefail

# Make sure everything .NET / Node might want to write ends up on a volume.
export HOME="${HOME:-/config}"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-/config/.config}"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-/config/.cache}"
export XDG_DATA_HOME="${XDG_DATA_HOME:-/config/.local/share}"
export CONFIG_DIR="${CONFIG_DIR:-/config}"

export DEEMIX_DATA_DIR="${DEEMIX_DATA_DIR:-/config_deemix/}"
export DEEMIX_MUSIC_DIR="${DEEMIX_MUSIC_DIR:-/downloads/}"
export DEEMIX_SERVER_PORT="${DEEMIX_SERVER_PORT:-${INTPORT:-6595}}"
export DEEMIX_HOST="${DEEMIX_HOST:-0.0.0.0}"

# .NET single-file bundles (if any) must extract somewhere writable.
export DOTNET_BUNDLE_EXTRACT_BASE_DIR="${DOTNET_BUNDLE_EXTRACT_BASE_DIR:-/tmp/.net}"

UMASK_SET="${UMASK_SET:-022}"
umask "$UMASK_SET"

# Check if an ARL environment var is set. This enables legacy behavior.
if [ -n "${ARL:-}" ]; then
    export DEEMIX_SINGLE_USER=true
fi

mkdir -p "$CONFIG_DIR" "$DEEMIX_DATA_DIR" "$DEEMIX_MUSIC_DIR" /tmp/.net 2>/dev/null || true

if [ ! -f "${DEEMIX_DATA_DIR}config.json" ] && [ "${AUTOCONFIG:-false}" = "true" ]; then
    echo "[entrypoint] Copying deemix configuration"
    cp -f /etc/deemix/config.json "${DEEMIX_DATA_DIR}config.json"
fi

lidarr_pid=""
deemix_pid=""
autoconfig_pid=""

start_lidarr() {
    /app/bin/Lidarr --nobrowser --data="${CONFIG_DIR}" &
    lidarr_pid=$!
}

start_deemix() {
    /deemix-server &
    deemix_pid=$!
}

shutdown() {
    trap - TERM INT
    for p in "$autoconfig_pid" "$lidarr_pid" "$deemix_pid"; do
        [ -n "$p" ] && kill -TERM "$p" 2>/dev/null || true
    done
    wait 2>/dev/null || true
}
trap shutdown TERM INT

start_deemix
start_lidarr

if [ "${AUTOCONFIG:-false}" = "true" ]; then
    /usr/local/bin/autoconfig.sh &
    autoconfig_pid=$!
fi

while true; do
    sleep 2

    if ! kill -0 "$deemix_pid" 2>/dev/null; then
        echo "[entrypoint] deemix exited unexpectedly, shutting down" >&2
        shutdown
        exit 1
    fi

    if [ -f /tmp/restart-lidarr ]; then
        rm -f /tmp/restart-lidarr
        echo "[entrypoint] restarting Lidarr to load plugin changes"
        kill -TERM "$lidarr_pid" 2>/dev/null || true
        wait "$lidarr_pid" 2>/dev/null || true
        start_lidarr
        continue
    fi

    if ! kill -0 "$lidarr_pid" 2>/dev/null; then
        echo "[entrypoint] Lidarr exited unexpectedly, shutting down" >&2
        shutdown
        exit 1
    fi
done
