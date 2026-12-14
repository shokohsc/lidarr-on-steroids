#!/usr/bin/env bash
# Automatic Lidarr configuration for the bundled Deemix plugin.
#
# This is the rootless replacement for the original s6 "setup" service. It never
# writes to the root filesystem: Lidarr stores everything under /config, and the
# processes are started/supervised by entrypoint.sh.
set -uo pipefail

url="http://localhost:8686"
urlPlugin="https://github.com/ta264/Lidarr.Plugin.Deemix"
loginPath="${DEEMIX_DATA_DIR:-/config_deemix/}login.json"
configXml="${CONFIG_DIR:-/config}/config.xml"
configDir="${CONFIG_DIR:-/config}"
apiKey=""

log() { echo "[autoconfig] $*"; }

apiCall() {
    curl -s \
        -X "$1" \
        -H "Content-Type: application/json" \
        -H "X-Api-Key: $apiKey" \
        -d "${3:-}" \
        "$url/api/v1/$2"
}

apiCallSilent() {
    curl -s \
        -X "$1" \
        -H "Content-Type: application/json" \
        -H "X-Api-Key: $apiKey" \
        -d "${3:-}" \
        -o /dev/null \
        -w "[autoconfig] $1 $2 %{http_code}\n" \
        "$url/api/v1/$2"
}

isPresent() {
    apiCall "GET" "$2" | grep -q "$1"
}

wait_for_lidarr() {
    log "Waiting for Lidarr on 8686..."
    while ! nc -z localhost 8686 2>/dev/null; do
        sleep 1
    done
}

read_api_key() {
    local key=""
    if [ -f "$configXml" ]; then
        key=$(sed -n 's:.*<ApiKey>\(.*\)</ApiKey>.*:\1:p' "$configXml" | head -n1)
    fi
    if [ -z "$key" ]; then
        key=$(curl -sS --retry-all-errors --retry 10 "$url/initialize.json" | jq -r '.apiKey // empty')
    fi
    apiKey="$key"
}

# (arl)
update_arl() {
    arl=$1

    log "Updating indexer"
    old=$(apiCall "GET" "indexer" | jq '.[] | select(.name=="Deemix")' 2>/dev/null)
    if [ -z "$old" ]; then
        value=$(jq -c --arg arl "$arl" '.fields[1].value = $arl' /etc/autoconfig/POST_indexer.json)
        apiCallSilent "POST" "indexer" "$value"
    else
        id=$(echo "$old" | jq '.id')
        value=$(echo "$old" | jq -c --arg arl "$arl" '.fields[1].value = $arl')
        apiCallSilent "PUT" "indexer/$id" "$value"
    fi

    log "Updating download client"
    old=$(apiCall "GET" "downloadclient" | jq '.[] | select(.name=="Deemix")' 2>/dev/null)
    if [ -z "$old" ]; then
        value=$(jq -c --arg arl "$arl" '.fields[4].value = $arl' /etc/autoconfig/POST_downloadclient.json)
        apiCallSilent "POST" "downloadclient" "$value"
    else
        id=$(echo "$old" | jq '.id')
        value=$(echo "$old" | jq -c --arg arl "$arl" '.fields[4].value = $arl')
        apiCallSilent "PUT" "downloadclient/$id" "$value"
    fi
}

install_plugin_if_needed() {
    local plugin
    plugin=$(apiCall "GET" "system/plugins" | jq '.[]|select(.name=="Deemix")' 2>/dev/null)

    if [ -n "$plugin" ] && [ "$(echo "$plugin" | jq .updateAvailable)" != "true" ]; then
        return 0
    fi

    log "Checking GitHub rate limit"
    local githubRate remaining reset delta
    githubRate=$(curl -s https://api.github.com/rate_limit | jq .rate 2>/dev/null)
    remaining=$(echo "$githubRate" | jq -r '.remaining // empty' 2>/dev/null)
    reset=$(echo "$githubRate" | jq -r '.reset // empty' 2>/dev/null)
    if [ "$remaining" = "0" ] && [ -n "$reset" ]; then
        delta=$(( reset - $(date +%s) + 5 ))
        log "Waiting GitHub rate limit reset: $delta seconds"
        [ "$delta" -gt 0 ] && sleep "$delta"
    fi

    log "Installing / updating Deemix plugin"
    apiCallSilent "POST" "command" '{"name":"InstallPlugin","githubUrl":"'"$urlPlugin"'"}'

    local tries=0
    while [ -z "$plugin" ] || [ "$(echo "$plugin" | jq .updateAvailable)" = "true" ]; do
        sleep 2
        plugin=$(apiCall "GET" "system/plugins" | jq '.[]|select(.name=="Deemix")' 2>/dev/null)
        tries=$((tries + 1))
        if [ "$tries" -gt 300 ]; then
            log "Timed out waiting for the Deemix plugin to be installed"
            return 1
        fi
    done

    log "Restarting Lidarr to load the Deemix plugin"
    touch /tmp/restart-lidarr
    # Wait for the supervisor to bring Lidarr down, then back up.
    while nc -z localhost 8686 2>/dev/null; do
        sleep 1
    done
    wait_for_lidarr
    read_api_key
}

wait_for_arl() {
    local arl=""
    while true; do
        arl=$(jq -r '.arl // empty' "$loginPath" 2>/dev/null)
        if [ -n "$arl" ] && [ "${#arl}" -gt 50 ]; then
            echo "$arl"
            return 0
        fi
        sleep 2
    done
}

wait_for_lidarr
read_api_key

install_plugin_if_needed || exit 1

if ! isPresent "/music" "rootFolder"; then
    log "Setting /music rootFolder"
    value=$(cat /etc/autoconfig/POST_rootFolder.json)
    apiCallSilent "POST" "rootFolder" "$value"
fi

if [ "$(apiCall "GET" "delayprofile" | jq '.[0].items[2].allowed' 2>/dev/null)" = "false" ]; then
    log "Allowing Deemix in the default delay profile"
    value=$(cat /etc/autoconfig/PUT_delayprofile.json)
    apiCallSilent "PUT" "delayprofile/1" "$value"
fi

log "Waiting for $loginPath to be filled..."
arl=$(wait_for_arl)
update_arl "$arl"

log "Configuration is up to date"

if [ -n "${FLAC2CUSTOM_ARGS:-}" ]; then
    if ! isPresent "flac2" "notification"; then
        log "Configuring flac2custom.sh custom script"
        value=$(cat /etc/autoconfig/POST_notification_flac2custom.json)
        apiCallSilent "POST" "notification" "$value"
    fi
fi

if ! isPresent "Clean Downloads" "notification"; then
    log "Configuring clean-downloads.sh custom script"
    value=$(cat /etc/autoconfig/POST_notification_clean_downloads.json)
    apiCallSilent "POST" "notification" "$value"
fi

log "Watching for ARL changes"

while true; do
    if inotifywait -qq -e modify,close_write "$loginPath" 2>/dev/null; then
        arl=$(jq -r '.arl // empty' "$loginPath" 2>/dev/null)
        if [ -n "$arl" ] && [ "${#arl}" -gt 50 ]; then
            update_arl "$arl"
        fi
    else
        sleep 5
    fi
done
