#!/bin/bash
# config.sh — Shared configuration loader for all scripts
# Source this file at the top of any script:
#   SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
#   source "$SCRIPTS_DIR/config.sh"
#
# Variables exported (grouped by section):
#
#   Server:     SERVER_HOSTNAME
#   Plex:       PLEX_URL, PLEX_TOKEN
#   API Keys:   API_KEY_RADARR, API_KEY_SONARR
#   Music:      MA_URL, MA_TOKEN, MA_HA_CONFIG
#   Discord:    DISCORD_ALERTS, DISCORD_NOTIFICATIONS, DISCORD_DESC_LIMIT
#   Paths:      KOMETA_CONFIG, METADATA_DIR, SCRIPTS_DIR, LOG_DIR, REPORT_DIR,
#               REPORTS_DIR, MOVIES_DIR, TV_DIR, BACKUP_DIR,
#               UMTK_CONFIG_DIR, UMTK_LOGS_DIR, UMTK_OUTPUT_DIR, IMAGEMAID_CONFIG_DIR,
#               COMPOSE_FILES (array)
#   Services:   PLEX_SERVICE, ARR_SERVICES (array), DOCKER_CONTAINERS (array),
#               SERVICES_HTTP_PROBES (array of "name|url|codes|severity|gate|origin"),
#               DNS_RESOLVER, DNS_TEST_NAME, DNS_EXPECT
#               UPNP_FORWARDS (array of "proto|port|client-ip"), UPNP_HEAL_UNIT
#   Thresholds: THRESH_DISK_ROOT_WARN, THRESH_DISK_ROOT_CRITICAL, THRESH_DISK_MEDIA_WARN,
#               THRESH_DISK_MEDIA_CRITICAL, THRESH_MEMORY_CRITICAL, THRESH_TEMP_CRITICAL,
#               THRESH_TEMP_WARN, THRESH_SMART_TEMP_WARN, THRESH_CONTAINER_RESTART_WARN,
#               THRESH_TASK_STALE_MIN, THRESH_BACKUP_MAX_AGE_DAYS,
#               THRESH_BACKUP_SIZE_DRIFT_PCT, THRESH_PIBOARD_DATA_STALE_MIN,
#               THRESH_RENAG_HOURS
#   Retention:  RETENTION_DAYS (+ aliases: RETENTION_LOGS_DAYS, RETENTION_BACKUPS_DAYS,
#               RETENTION_UMTK_LOGS_DAYS)
#   Notify:     NOTIFY_ON_SUCCESS, NOTIFY_ON_FAILURE, FOOTER_PREFIX
#   Defaults:   MEDIA_ANALYZER_DIR, MEDIA_ANALYZER_THRESHOLD_GB, MEDIA_ANALYZER_MIN_BITRATE,
#               ENCODE_QUEUE_DIR, ENCODE_QUEUE_LIMIT, ENCODE_QUEUE_MIN_SIZE_GB, ENCODE_QUEUE_HEVC_RATIO
#   Functions:  discord_notify(), remote_image_digest(), image_update_available(),
#               container_update_available(), ma_token(), ma_api()

# Determine scripts directory (caller should set SCRIPTS_DIR before sourcing, or we detect it)
if [ -z "$SCRIPTS_DIR" ]; then
    SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

CONFIG_FILE="$SCRIPTS_DIR/config.yml"

# cron runs with a minimal PATH (/usr/bin:/bin). System tools such as smartctl,
# hdparm and smartd live in /usr/sbin, so a `command -v smartctl` guard would
# silently disable the SMART checks under cron while passing in an SSH session.
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "ERROR: Shared config not found: $CONFIG_FILE" >&2
    exit 1
fi

# --- YAML parser (pure awk, no python dependency) ---

_cfg() {
    # Usage: _cfg "section.key" [default]
    local key="$1" default="${2:-}"
    local value=""
    local section="" field=""

    if [[ "$key" == *.* ]]; then
        section="${key%%.*}"
        field="${key#*.}"
    else
        field="$key"
    fi

    if [ -n "$section" ]; then
        value=$(awk -v section="$section:" -v field="$field:" '
            $0 ~ "^" section { in_section=1; next }
            in_section && /^[a-z_]/ { in_section=0 }
            in_section && $0 ~ "^  " field {
                sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "")
                sub(/[[:space:]]+#.*$/, "")
                print
                exit
            }
        ' "$CONFIG_FILE")
    else
        value=$(awk -v field="$field:" '
            $0 ~ "^" field {
                sub(/^[^:]+:[[:space:]]*/, "")
                sub(/[[:space:]]+#.*$/, "")
                print
                exit
            }
        ' "$CONFIG_FILE")
    fi

    # Expand ~ to $HOME
    value="${value/#\~/$HOME}"

    printf '%s' "${value:-$default}"
}

_cfg_list() {
    # Parse YAML list items (lines starting with "    - " under section.subsection)
    local section="$1" subsection="$2"
    awk -v section="$section:" -v subsection="$subsection:" '
        $0 ~ "^" section { in_section=1; next }
        in_section && /^[a-z_]/ { in_section=0 }
        in_section && $0 ~ "^  " subsection { in_subsection=1; next }
        in_subsection && /^    - / { sub(/^[[:space:]]*- /, ""); sub(/[[:space:]]+#.*$/, ""); print; next }
        in_subsection && /^  [a-z_]/ { in_subsection=0 }
        in_subsection && /^[a-z_]/ { in_subsection=0; in_section=0 }
    ' "$CONFIG_FILE"
}

# --- Load configuration ---

# Server
SERVER_HOSTNAME="$(_cfg server.hostname)"

# Plex
PLEX_URL="$(_cfg plex.url "http://localhost:32400")"
PLEX_TOKEN="$(_cfg plex.token)"

# API Keys (optional — scripts skip checks if empty)
API_KEY_RADARR="$(_cfg api_keys.radarr)"
API_KEY_SONARR="$(_cfg api_keys.sonarr)"

# Music Assistant (optional — healthcheck/PiBoard degrade gracefully if unreachable)
MA_URL="$(_cfg music.url "http://localhost:8095")"
MA_TOKEN="$(_cfg music.token)"
MA_HA_CONFIG="$(_cfg music.ha_config "$HOME/docker/homeassistant/config")"

# Discord
DISCORD_ALERTS="$(_cfg discord.alerts)"
DISCORD_NOTIFICATIONS="$(_cfg discord.notifications)"
DISCORD_DESC_LIMIT=4000               # Discord embed description char limit (API constant)

# Paths — media
MOVIES_DIR="$(_cfg media.movies)"
TV_DIR="$(_cfg media.tv)"

# Paths — tool installations
KOMETA_CONFIG="$(_cfg tools.kometa)"
METADATA_DIR="$KOMETA_CONFIG/metadata"
UMTK_CONFIG_DIR="$(_cfg tools.umtk)"
UMTK_LOGS_DIR="$(_cfg tools.umtk)/logs"
UMTK_OUTPUT_DIR="$(_cfg tools.umtk_output "$HOME/UMTK/kometa")"
UMTK_OUTPUT_DIR="${UMTK_OUTPUT_DIR/#\~/$HOME}"
IMAGEMAID_CONFIG_DIR="$(_cfg tools.imagemaid)"

# Paths — script output
LOG_DIR="$(_cfg output.logs)"
REPORT_DIR="$(_cfg output.reports)"

# Paths — backup destinations
BACKUP_DIR="$(_cfg backup.configs)"
REPORTS_DIR="$(_cfg backup.reports)"

# Compose files to back up
mapfile -t COMPOSE_FILES < <(_cfg_list tools compose_files)
COMPOSE_FILES=("${COMPOSE_FILES[@]/#\~/$HOME}")

# Services
PLEX_SERVICE="$(_cfg services.plex "plexmediaserver")"
mapfile -t ARR_SERVICES < <(_cfg_list services arr)
mapfile -t DOCKER_CONTAINERS < <(_cfg_list services docker_containers)
# HTTP probes: "name|url|expected codes|severity|gate|origin"
#   severity = issue|warning, gate = container:<name>|always, origin = local|remote
mapfile -t SERVICES_HTTP_PROBES < <(_cfg_list services http_probes)

# LAN DNS resolver, queried directly on :53 — an HTTP probe of the AdGuard UI
# passes while the resolver listener itself is dead
DNS_RESOLVER="$(_cfg services.dns_resolver)"
DNS_TEST_NAME="$(_cfg services.dns_test_name "piboard.felix-ho.de")"
DNS_EXPECT="$(_cfg services.dns_expect)"

# UPnP forwards the router must hold — Plex remote access and the NetBird control
# plane. The FRITZ!Box drops UPnP-created mappings on an IGD reconnect, so the
# heal unit re-asserts them on a timer and healthcheck heals through it.
# Entry: "proto|port|internal client IP"
mapfile -t UPNP_FORWARDS < <(_cfg_list services upnp_forwards)
UPNP_HEAL_UNIT="$(_cfg services.upnp_heal_unit "netbird-upnp.service")"

# NetBird control-plane names that must resolve on this host. If one is missing
# from /etc/hosts the agent falls through to public DNS, dials the WAN IP and
# dies with "no route to host" - which no service restart can repair.
# Entry: "name|expected IP"
mapfile -t NETBIRD_CONTROL_DNS < <(_cfg_list services netbird_control_dns)

# Thresholds (hardcoded — sensible defaults for most systems)
THRESH_DISK_ROOT_WARN=80
THRESH_DISK_ROOT_CRITICAL=90
THRESH_DISK_MEDIA_WARN=85             # media drive warning tier (critical below)
THRESH_DISK_MEDIA_CRITICAL=95
THRESH_MEMORY_CRITICAL=95
THRESH_TEMP_CRITICAL=80
THRESH_TEMP_WARN=70
THRESH_SMART_TEMP_WARN=55             # HDD/SSD SMART temperature (°C)
THRESH_CONTAINER_RESTART_WARN=3
THRESH_TASK_STALE_MIN=1560            # ~26h — alert if scheduled task hasn't run
THRESH_BACKUP_MAX_AGE_DAYS=8          # weekly backup + 1 day grace
THRESH_BACKUP_SIZE_DRIFT_PCT=40       # shrink vs. the previous archive that is suspicious
THRESH_PIBOARD_DATA_STALE_MIN=15      # dashboard collector heartbeat (runs every minute)
THRESH_RENAG_HOURS=6                  # re-alert an unchanged issue after N hours

# Retention (single config value, applied uniformly)
RETENTION_DAYS="$(_cfg retention_days 30)"
RETENTION_LOGS_DAYS="$RETENTION_DAYS"
RETENTION_BACKUPS_DAYS="$RETENTION_DAYS"
RETENTION_UMTK_LOGS_DAYS="$RETENTION_DAYS"

# Notifications
NOTIFY_ON_SUCCESS="$(_cfg notifications.on_success true)"
NOTIFY_ON_FAILURE="$(_cfg notifications.on_failure true)"
FOOTER_PREFIX="$SERVER_HOSTNAME"

# Ensure log and report directories exist
mkdir -p "$LOG_DIR" "$REPORT_DIR"

# Media Analyzer defaults (override via CLI flags)
MEDIA_ANALYZER_DIR="$TV_DIR"
MEDIA_ANALYZER_THRESHOLD_GB=5
MEDIA_ANALYZER_MIN_BITRATE=1000

# Encode Queue defaults (override via CLI flags)
ENCODE_QUEUE_DIR="$TV_DIR"
ENCODE_QUEUE_LIMIT=50
ENCODE_QUEUE_MIN_SIZE_GB=1
ENCODE_QUEUE_HEVC_RATIO=45

# --- Music Assistant helpers ---
# The MA server speaks JSON-RPC over HTTP: POST <url>/api with a bearer token.
# When music.token is empty we reuse the long-lived token the Home Assistant
# integration created (valid for a year), so no credential is duplicated here.

# Echo the bearer token to use, or nothing when none is available.
ma_token() {
    if [ -n "$MA_TOKEN" ]; then
        printf '%s' "$MA_TOKEN"
        return 0
    fi
    local entries="$MA_HA_CONFIG/.storage/core.config_entries"
    [ -f "$entries" ] || return 1
    python3 - "$entries" <<'PY' 2>/dev/null
import json
import sys
from pathlib import Path

entries = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))["data"]["entries"]
print(next((e["data"]["token"] for e in entries if e["domain"] == "music_assistant"), ""))
PY
}

# Echo the raw JSON reply of one MA command (empty when the API is unreachable).
# Usage: ma_api <command> [json-args]
ma_api() {
    local command="$1" args="${2:-{\}}" token body
    token=$(ma_token) || return 1
    [ -n "$token" ] || return 1
    body=$(jq -cn --arg c "$command" --argjson a "$args" '{message_id: 1, command: $c, args: $a}') || return 1
    curl -s --max-time 5 -H "Authorization: Bearer $token" \
        -H 'Content-Type: application/json' -d "$body" "$MA_URL/api" 2>/dev/null
}

# --- Docker image helpers ---
# Digest comparison shared by the PiBoard collector and maintenance.sh. Multi-arch
# tags (kometateam/kometa, ghcr.io/dannyvfilms/floppy, openthread/border-router)
# must be compared through buildx: `docker manifest inspect` only returns the
# per-platform manifests, whose digests never match the multi-arch index digest
# stored in .RepoDigests — that made every check report "update available".

# Registry digest of an image tag, without pulling it. Empty when unknown.
remote_image_digest() {
    local image="$1" digest
    digest=$(timeout 30 docker buildx imagetools inspect "$image" \
        --format '{{.Manifest.Digest}}' 2>/dev/null | head -1)
    if [ -z "$digest" ]; then
        # Fallback for single-arch images and hosts without buildx
        digest=$(timeout 30 docker manifest inspect "$image" 2>/dev/null \
            | jq -r '.config.digest // empty' 2>/dev/null)
    fi
    printf '%s' "$digest"
}

# Echo true when the registry tag points at a newer digest than the local image.
# Unknown digests count as "no update" — never pull just to find out. Pass an
# already fetched registry digest as $2 to skip the second registry request.
image_update_available() {
    local image="$1" remote_digest="${2:-}" local_digest
    if [ -z "$image" ]; then
        echo false
        return 0
    fi
    local_digest=$(docker image inspect "$image" \
        --format='{{index .RepoDigests 0}}' 2>/dev/null | cut -d'@' -f2)
    if [ -z "$remote_digest" ]; then
        remote_digest=$(remote_image_digest "$image")
    fi
    if [ -n "$local_digest" ] && [ -n "$remote_digest" ] \
        && [ "$local_digest" != "$remote_digest" ]; then
        echo true
    else
        echo false
    fi
}

# Echo true when a container is not running the current image of its tag: either a
# newer image sits in the image store but the container was never recreated, or the
# registry tag has moved past the local one. Never pulls. Pass an already fetched
# registry digest as $3 to avoid a second registry request.
container_update_available() {
    local container="$1" image="$2" registry_digest="${3:-}" running_id tag_id
    if [ -z "$container" ] || [ -z "$image" ]; then
        echo false
        return 0
    fi
    running_id=$(docker inspect --format='{{.Image}}' "$container" 2>/dev/null)
    tag_id=$(docker image inspect --format='{{.Id}}' "$image" 2>/dev/null)
    if [ -n "$running_id" ] && [ -n "$tag_id" ] && [ "$running_id" != "$tag_id" ]; then
        echo true
        return 0
    fi
    image_update_available "$image" "$registry_digest"
}

# --- Discord helpers ---
# Shared by all scripts. Set NO_DISCORD=true in your script to suppress.

# Color constants
DISCORD_COLOR_SUCCESS=3066993         # Green
DISCORD_COLOR_WARNING=16776960        # Yellow
DISCORD_COLOR_ERROR=16711680          # Red

# Send a Discord embed notification
# Usage: discord_notify <level> <title> <description>
#   level: success | warning | error
#   title: embed title (short, no emoji needed — added automatically)
#   description: embed body (markdown supported, keep it brief)
#
# Respects NOTIFY_ON_SUCCESS / NOTIFY_ON_FAILURE preferences.
# Footer auto-includes: hostname • script name • duration (if START_TIME is set)
discord_notify() {
    local level="$1" title="$2" description="${3:-}"
    [ "$NO_DISCORD" = true ] && return

    local webhook="" color=0
    case "$level" in
        success)
            [ "$NOTIFY_ON_SUCCESS" != true ] && return
            webhook="$DISCORD_NOTIFICATIONS"
            color=$DISCORD_COLOR_SUCCESS
            ;;
        warning)
            [ "$NOTIFY_ON_FAILURE" != true ] && return
            webhook="$DISCORD_ALERTS"
            color=$DISCORD_COLOR_WARNING
            ;;
        error)
            [ "$NOTIFY_ON_FAILURE" != true ] && return
            webhook="$DISCORD_ALERTS"
            color=$DISCORD_COLOR_ERROR
            ;;
    esac

    [[ -z "$webhook" ]] && return

    # Truncate description to Discord limit
    if [ ${#description} -gt $DISCORD_DESC_LIMIT ]; then
        description="${description:0:$((DISCORD_DESC_LIMIT - 20))}…

*(truncated)*"
    fi

    # Build footer: hostname • script name • duration
    local footer="$FOOTER_PREFIX"
    [ -n "$SCRIPT_NAME" ] && footer="$footer • $SCRIPT_NAME"
    if [ -n "$START_TIME" ]; then
        local elapsed=$(( $(date +%s) - START_TIME ))
        footer="$footer • ${elapsed}s"
    fi

    local payload
    payload=$(jq -n \
        --arg title "$title" \
        --arg desc "$description" \
        --argjson color "$color" \
        --arg footer "$footer" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{embeds: [{title: $title, description: $desc, color: $color, footer: {text: $footer}, timestamp: $ts}]}')

    curl -s -H "Content-Type: application/json" -d "$payload" "$webhook" >/dev/null 2>&1
}
