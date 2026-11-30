#!/bin/bash
# Plex Media Server Stack - Health Check
# Runs silently, only sends Discord alerts on failures
# Schedule via crontab for automated monitoring

####### HELP #######
if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    cat <<'HELP'
Health Check — Silent automated health check for the media server stack.

Usage: healthcheck.sh [-h|--help] [--no-discord]

Checks systemd services, Docker containers, disk/memory/temperature,
Plex connectivity, API endpoints, and scheduled task recency.

Features:
  - Auto-restarts Docker containers that are down
  - Suppresses repeated alerts for the same issue (no spam)
  - Sends a recovery notification when all issues are resolved

Options:
  -h, --help        Show this help message
  --no-discord      Skip Discord notifications

Only sends a Discord alert when issues are found.
Schedule: every 30 minutes via crontab
HELP
    exit 0
fi

NO_DISCORD=false
[[ "$1" == "--no-discord" || "$2" == "--no-discord" ]] && NO_DISCORD=true

####### CONFIGURATION #######
SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTS_DIR/config.sh"

# Ensure systemd user bus environment is present under cron
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"

LOG_FILE="$LOG_DIR/healthcheck/healthcheck_$(date +%Y%m%d).log"
LAST_ALERT_FILE="$LOG_DIR/healthcheck/.healthcheck_last_alert"
mkdir -p "$LOG_DIR/healthcheck"

# Redirect all output to log file (append — only logs failures)
exec 2>> "$LOG_FILE"

ISSUES=()
WARNINGS=()
PLEX_DOWN=false

SCRIPT_NAME="healthcheck.sh"

# Check systemd services
for service in "$PLEX_SERVICE" "${ARR_SERVICES[@]}"; do
    # tailscaled has dedicated auto-start/auto-reconnect handling below
    [[ "$service" == "tailscaled" ]] && continue
    if ! systemctl is-active --quiet "$service" 2>/dev/null; then
        ISSUES+=("Service $service is down")
        [[ "$service" == "$PLEX_SERVICE" ]] && PLEX_DOWN=true
    fi
done

# Check Tailscale (remote access VPN & auto-reconnect)
if ! systemctl is-active --quiet tailscaled 2>/dev/null; then
    echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-START: tailscaled inactive, starting service" >> "$LOG_FILE"
    sudo systemctl start tailscaled 2>/dev/null
    sleep 2
    if ! systemctl is-active --quiet tailscaled 2>/dev/null; then
        WARNINGS+=("Tailscale (tailscaled) is not running — remote access unavailable")
    fi
elif ! tailscale status >/dev/null 2>&1; then
    echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RECONNECT: tailscale stalled, restarting service" >> "$LOG_FILE"
    sudo systemctl restart tailscaled 2>/dev/null
    sleep 3
    if ! tailscale status >/dev/null 2>&1; then
        WARNINGS+=("Tailscale is running but not connected (may need re-auth: sudo tailscale up)")
    else
        echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RECONNECT: tailscale recovered successfully" >> "$LOG_FILE"
        WARNINGS+=("Tailscale connection was stalled and was auto-reconnected")
    fi
fi

# Check PiBoard action API sidecar (port 5052 & systemd user service)
piboard_api_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://localhost:5052/api/actions/tasks" 2>/dev/null)
if [ "$piboard_api_http" != "200" ]; then
    echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RESTART: piboard-api HTTP $piboard_api_http, restarting service" >> "$LOG_FILE"
    systemctl --user restart piboard-api.service 2>/dev/null
    sleep 2
    piboard_api_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 "http://localhost:5052/api/actions/tasks" 2>/dev/null)
    if [ "$piboard_api_http" != "200" ]; then
        WARNINGS+=("PiBoard action API not responding (HTTP $piboard_api_http)")
    fi
fi

# Check Docker containers (auto-restart if down)
RESTARTED=()
for container in "${DOCKER_CONTAINERS[@]}"; do
    if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${container}$"; then
        # Attempt auto-restart via compose
        compose_dir="$HOME/docker/$container"
        case "$container" in
            matter-server|otbr|music-assistant) compose_dir="$HOME/docker/homeassistant" ;;
            floppy-redis) compose_dir="$HOME/docker/floppy" ;;
            homeboard) compose_dir="$HOME/git/homeboard" ;;
        esac
        if [ -f "$compose_dir/docker-compose.yml" ]; then
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RESTART: attempting $container" >> "$LOG_FILE"
            docker compose -f "$compose_dir/docker-compose.yml" up -d "$container" >/dev/null 2>&1
            RESTARTED+=("$container")
        fi
    fi
done

# If any containers were restarted, wait and re-check
if [ ${#RESTARTED[@]} -gt 0 ]; then
    sleep 10
    for container in "${RESTARTED[@]}"; do
        if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${container}$"; then
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RESTART: $container recovered" >> "$LOG_FILE"
        else
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RESTART: $container FAILED" >> "$LOG_FILE"
            ISSUES+=("Container $container is down (auto-restart failed)")
        fi
    done
fi

# Check Docker container health status (auto-heal unhealthy containers)
for container in "${DOCKER_CONTAINERS[@]}"; do
    health=$(docker inspect --format='{{.State.Health.Status}}' "$container" 2>/dev/null)
    if [[ "$health" == "unhealthy" ]]; then
        echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: container $container is unhealthy, restarting" >> "$LOG_FILE"
        docker restart "$container" >/dev/null 2>&1
        sleep 5
        post_health=$(docker inspect --format='{{.State.Health.Status}}' "$container" 2>/dev/null)
        if [[ "$post_health" == "unhealthy" ]]; then
            ISSUES+=("Container $container is unhealthy (auto-restart failed)")
        else
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: $container restart initiated (status: ${post_health:-starting})" >> "$LOG_FILE"
            WARNINGS+=("Container $container was unhealthy and was auto-restarted")
        fi
    fi
done

# Check Docker container restart counts. RestartCount is a lifetime total, so one
# past crash loop (e.g. otbr during a firmware hiccup) warned every 30 minutes
# forever. Compare against the previous check instead and only report containers
# that restarted since then; the first sighting just records the baseline.
RESTART_STATE_FILE="$LOG_DIR/healthcheck/.container-restart-counts"
declare -A prev_restarts=()
if [ -f "$RESTART_STATE_FILE" ]; then
    while IFS='=' read -r _ctr_name _ctr_count; do
        [ -n "$_ctr_name" ] && prev_restarts["$_ctr_name"]="$_ctr_count"
    done < "$RESTART_STATE_FILE"
fi
restart_state=""
# Timestamp of the previous check bounds the log excerpt in the crash report below.
since_last_check=""
if [ -f "$RESTART_STATE_FILE" ]; then
    since_last_check=$(date -d "@$(stat -c %Y "$RESTART_STATE_FILE")" '+%Y-%m-%dT%H:%M:%S' 2>/dev/null)
fi
for container in "${DOCKER_CONTAINERS[@]}"; do
    restarts=$(docker inspect --format='{{.RestartCount}}' "$container" 2>/dev/null)
    if [ -z "$restarts" ]; then
        continue
    fi
    restart_state+="$container=$restarts"$'\n'
    previous="${prev_restarts[$container]:-}"
    [ -z "$previous" ] && continue
    if [ "$restarts" -gt "$previous" ]; then
        restart_delta=$(( restarts - previous ))
        # Container logs die with the next recreate and journald only keeps dockerd's
        # view, so the 27 unexplained otbr restarts of 2026-11-28 left no evidence at
        # all. Persist the exit state plus everything logged since the previous check.
        crash_log="$LOG_DIR/healthcheck/container-crashes.log"
        mkdir -p "$LOG_DIR/healthcheck"
        {
            printf '=== %s  %s restarted %s time(s) (%s total)\n' \
                "$(date '+%Y-%m-%d %H:%M:%S')" "$container" "$restart_delta" "$restarts"
            docker inspect --format '  exit={{.State.ExitCode}} oom={{.State.OOMKilled}} error="{{.State.Error}}" last_start={{.State.StartedAt}} image={{.Config.Image}}' "$container" 2>/dev/null
            if [ -n "$since_last_check" ]; then
                timeout 10 docker logs --since "$since_last_check" "$container" 2>&1 | tail -25 | sed 's/^/  | /'
            else
                timeout 10 docker logs --tail 25 "$container" 2>&1 | sed 's/^/  | /'
            fi
            echo
        } >> "$crash_log" 2>&1

        if [ "$restart_delta" -gt "$THRESH_CONTAINER_RESTART_WARN" ]; then
            ISSUES+=("Container $container restarted $restart_delta times since the last check ($restarts total, crash loop) — see $crash_log")
        else
            WARNINGS+=("Container $container restarted $restart_delta time(s) since the last check ($restarts total) — see $crash_log")
        fi
    fi
done
printf '%s' "$restart_state" > "$RESTART_STATE_FILE"

# Check disk space (root)
disk_usage=$(df / | awk 'NR==2 {print $5}' | tr -d '%')
if [ "$disk_usage" -gt "$THRESH_DISK_ROOT_WARN" ]; then
    # Auto-prune Plex PhotoTranscoder cache older than 30 days on elevated disk usage
    PHOTO_CACHE="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Cache/PhotoTranscoder"
    if [ -d "$PHOTO_CACHE" ]; then
        pruned_count=$(find "$PHOTO_CACHE" -type f -mtime +30 2>/dev/null | wc -l)
        if [ "$pruned_count" -gt 0 ]; then
            find "$PHOTO_CACHE" -type f -mtime +30 -delete 2>/dev/null
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-PRUNE: deleted $pruned_count aged PhotoTranscoder cache files" >> "$LOG_FILE"
            disk_usage=$(df / | awk 'NR==2 {print $5}' | tr -d '%')
            WARNINGS+=("Root disk was at ${disk_usage}%: auto-pruned $pruned_count old PhotoTranscoder cache files")
        fi
    fi
fi
if [ "$disk_usage" -gt "$THRESH_DISK_ROOT_CRITICAL" ]; then
    ISSUES+=("Root disk at ${disk_usage}%")
fi

# Check disk space (media drive & auto-remount if dropped)
MEDIA_MOUNT=$(dirname "$MOVIES_DIR")
if ! mountpoint -q "$MEDIA_MOUNT" 2>/dev/null; then
    echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-MOUNT: media drive $MEDIA_MOUNT dropped, attempting mount -a" >> "$LOG_FILE"
    sudo mount -a 2>/dev/null
    sleep 2
fi

if mountpoint -q "$MEDIA_MOUNT" 2>/dev/null; then
    media_usage=$(df "$MEDIA_MOUNT" | awk 'NR==2 {print $5}' | tr -d '%')
    if [ "$media_usage" -gt "$THRESH_DISK_MEDIA_CRITICAL" ]; then
        ISSUES+=("Media drive at ${media_usage}%")
    fi
else
    ISSUES+=("Media drive $MEDIA_MOUNT not mounted (auto-mount failed)")
fi

# Check memory
mem_pct=$(free | awk '/Mem:/ {printf "%.0f", ($3/$2)*100}')
if [ "$mem_pct" -gt "$THRESH_MEMORY_CRITICAL" ]; then
    ISSUES+=("Memory at ${mem_pct}%")
fi

# Check swap usage (high swap on Pi = early OOM warning)
swap_total=$(free | awk '/Swap:/ {print $2}')
if [ "$swap_total" -gt 0 ]; then
    swap_pct=$(free | awk '/Swap:/ {printf "%.0f", ($3/$2)*100}')
    if [ "$swap_pct" -gt 80 ]; then
        WARNINGS+=("Swap at ${swap_pct}% (OOM risk)")
    fi
fi

# Check zombie processes (guard against PID leaks)
zombie_count=$(ps aux 2>/dev/null | awk '$8 ~ /^Z/ { count++ } END { print count+0 }')
if [ -n "$zombie_count" ] && [ "$zombie_count" -gt 15 ]; then
    WARNINGS+=("$zombie_count zombie processes detected")
fi

# Check temperature
max_temp_c=0
for thermal in /sys/class/thermal/thermal_zone*/temp; do
    if [ -r "$thermal" ]; then
        temp_c=$(( $(cat "$thermal") / 1000 ))
        [ "$temp_c" -gt "$max_temp_c" ] && max_temp_c="$temp_c"
    fi
done
if [ "$max_temp_c" -gt "$THRESH_TEMP_CRITICAL" ]; then
    ISSUES+=("CPU temperature at ${max_temp_c}°C")
elif [ "$max_temp_c" -gt "${THRESH_TEMP_WARN:-70}" ]; then
    WARNINGS+=("CPU temperature elevated at ${max_temp_c}°C")
fi

# Check hardware throttling & under-voltage (Raspberry Pi telemetry)
if command -v vcgencmd >/dev/null 2>&1; then
    throttled_val=$(vcgencmd get_throttled 2>/dev/null | awk -F'=' '{print $2}')
    if [ -n "$throttled_val" ] && [ "$throttled_val" != "0x0" ]; then
        throttled_int=$((throttled_val))
        if (( (throttled_int & 0x1) != 0 )); then
            ISSUES+=("Hardware under-voltage detected (power supply issue)")
        elif (( (throttled_int & 0x10000) != 0 )); then
            WARNINGS+=("Hardware under-voltage has occurred since boot (check power supply)")
        fi
        if (( (throttled_int & 0x6) != 0 )); then
            WARNINGS+=("CPU is currently throttled / frequency capped")
        elif (( (throttled_int & 0x60000) != 0 )); then
            WARNINGS+=("CPU throttling has occurred since boot")
        fi
    fi
fi

# Check Plex connectivity (skip remaining Plex checks if service is already down)
if [ "$PLEX_DOWN" = false ]; then
    if ! curl -s --max-time 5 -o /dev/null "$PLEX_URL/identity"; then
        ISSUES+=("Plex not responding at $PLEX_URL")
        PLEX_DOWN=true
    fi
fi

# Check Plex token validity (only if Plex is reachable)
if [ "$PLEX_DOWN" = false ] && [ -n "$PLEX_TOKEN" ]; then
    plex_resp=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" "$PLEX_URL/library/sections?X-Plex-Token=$PLEX_TOKEN")
    if [ "$plex_resp" == "401" ]; then
        ISSUES+=("Plex token is invalid (401 Unauthorized)")
    fi
fi

# Check Radarr API (only if service isn't already flagged as down)
if [ -n "$API_KEY_RADARR" ]; then
    radarr_down=false
    for issue in "${ISSUES[@]}"; do
        [[ "$issue" == *"radarr"* ]] && radarr_down=true && break
    done
    if [ "$radarr_down" = false ]; then
        radarr_resp=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" "http://localhost:7878/api/v3/system/status?apikey=$API_KEY_RADARR")
        if [ "$radarr_resp" != "200" ]; then
            ISSUES+=("Radarr API not responding (HTTP $radarr_resp)")
        fi
    fi
fi

# Check Sonarr API (only if service isn't already flagged as down)
if [ -n "$API_KEY_SONARR" ]; then
    sonarr_down=false
    for issue in "${ISSUES[@]}"; do
        [[ "$issue" == *"sonarr"* ]] && sonarr_down=true && break
    done
    if [ "$sonarr_down" = false ]; then
        sonarr_resp=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" "http://localhost:8989/api/v3/system/status?apikey=$API_KEY_SONARR")
        if [ "$sonarr_resp" != "200" ]; then
            ISSUES+=("Sonarr API not responding (HTTP $sonarr_resp)")
        fi
    fi
fi

# Check Bazarr web UI (if container is running and not already flagged)
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^bazarr$"; then
    bazarr_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:6767/" 2>/dev/null)
    if [ "$bazarr_http" != "200" ] && [ "$bazarr_http" != "302" ]; then
        ISSUES+=("Bazarr web UI not responding at http://localhost:6767 (HTTP $bazarr_http)")
    fi
fi

# Check PiBoard dashboard (if container is running)
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^piboard$"; then
    piboard_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:5051/" 2>/dev/null)
    if [ "$piboard_http" != "200" ]; then
        ISSUES+=("PiBoard dashboard not responding at http://localhost:5051 (HTTP $piboard_http)")
    fi
fi

# Check Homeboard dashboard (if container is running)
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^homeboard$"; then
    homeboard_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:7070/" 2>/dev/null)
    if [ "$homeboard_http" != "200" ]; then
        WARNINGS+=("Homeboard dashboard not responding at http://localhost:7070 (HTTP $homeboard_http)")
    fi
fi

# Check Home Assistant web UI (if container is running)
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^homeassistant$"; then
    ha_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:8123/" 2>/dev/null)
    if [ "$ha_http" != "200" ] && [ "$ha_http" != "302" ]; then
        ISSUES+=("Home Assistant not responding at http://localhost:8123 (HTTP $ha_http)")
    fi
fi

# Check Matter Server WebSocket endpoint (if container is running)
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^matter-server$"; then
    matter_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 "http://localhost:5580/" 2>/dev/null)
    if [ "$matter_http" != "200" ] && [ "$matter_http" != "404" ] && [ "$matter_http" != "400" ]; then
        WARNINGS+=("Matter Server not responding at http://localhost:5580 (HTTP $matter_http)")
    fi
fi

# Check Music Assistant (if container is running)
# The web UI can stay up while a provider (Tidal, Sonos, AirPlay Receiver …) is
# broken, so probe the API too: /info reports the master server state and
# config/providers carries a per-provider status + last_error.
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^music-assistant$"; then
    ma_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "$MA_URL/" 2>/dev/null)
    if [ "$ma_http" != "200" ]; then
        ISSUES+=("Music Assistant not responding at $MA_URL (HTTP $ma_http)")
    else
        ma_info=$(curl -s --max-time 5 "$MA_URL/info" 2>/dev/null)
        ma_status=$(echo "$ma_info" | jq -r '.status // empty' 2>/dev/null)
        ma_version=$(echo "$ma_info" | jq -r '.server_version // empty' 2>/dev/null)
        if [ -z "$ma_status" ]; then
            ISSUES+=("Music Assistant has no /info payload at $MA_URL (master server not ready)")
        elif [ "$ma_status" != "running" ]; then
            ISSUES+=("Music Assistant reports status '$ma_status' (expected running)")
        fi

        ma_providers=$(ma_api config/providers 2>/dev/null)
        if echo "$ma_providers" | jq -e 'type == "array"' >/dev/null 2>&1; then
            ma_broken=$(echo "$ma_providers" | jq -r '
                [ .[] | select(.enabled and (((.last_error // "") | length) > 0 or (.status // "") != "loaded"))
                  | "\(.default_name // .domain) [\(.status // "unknown")]"
                    + (if ((.last_error // "") | length) > 0 then ": \(.last_error)" else "" end) ]
                | join("; ")' 2>/dev/null)
            [ -n "$ma_broken" ] && WARNINGS+=("Music Assistant provider warning: $ma_broken")

            # Log-only heartbeat: a speaker in standby legitimately disappears from
            # players/all, so the player count must never raise a warning.
            ma_players=$(ma_api players/all 2>/dev/null)
            ma_player_info=$(echo "$ma_players" | jq -r '
                if type == "array" then
                    "\(length) player(s) known, \([.[] | select(.available)] | length) online"
                else "players unknown" end' 2>/dev/null)
            echo "[$(date +%Y-%m-%d\ %H:%M)] MUSIC: Music Assistant v${ma_version:-?} — ${ma_player_info:-no player data}" >> "$LOG_FILE"
        fi
    fi
fi

# Check AdGuard Home on lumos
adguard_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 -L "http://lumos/" 2>/dev/null)
if [ "$adguard_http" != "200" ] && [ "$adguard_http" != "302" ]; then
    WARNINGS+=("AdGuard Home on lumos not responding at http://lumos (HTTP $adguard_http)")
fi

# Check internet connectivity & DNS resolution
has_internet=true
if ! ping -c 2 -W 3 8.8.8.8 >/dev/null 2>&1 && ! ping -c 2 -W 3 1.1.1.1 >/dev/null 2>&1; then
    has_internet=false
    ISSUES+=("No internet connectivity")
elif ! getent hosts api.themoviedb.org >/dev/null 2>&1 && ! getent hosts raw.githubusercontent.com >/dev/null 2>&1; then
    WARNINGS+=("DNS resolution failed (nameserver unreachable or degraded)")
elif ! curl -s --max-time 5 --retry 1 -L -o /dev/null "https://api.themoviedb.org"; then
    WARNINGS+=("TMDb API unreachable (internet may be degraded)")
fi

# Check UMTK last run (should have run within threshold)
latest_umtk=$(find "$UMTK_LOGS_DIR" -name "UMTK_*.log" -mmin -$THRESH_TASK_STALE_MIN 2>/dev/null | head -1)
if [ -z "$latest_umtk" ]; then
    WARNINGS+=("UMTK has not run in over 26 hours")
fi

# Check UMTK overlay files (Kometa aborts its run when a referenced overlay file
# is missing, empty, or has no overlay definitions — a bare "overlays:" key,
# "overlays: {}", "overlays: []" and comment-only files all parse to an empty
# overlay block). Shared by the check and the post-repair re-check.
umtk_overlay_is_valid() {
    awk '
        /^overlays:[[:space:]]*$/ { seen = 1; next }
        seen && /^[[:space:]]+[^[:space:]#]/ { ok = 1; exit }
        END { exit !(seen && ok) }
    ' "$1" 2>/dev/null
}
if [ -d "$UMTK_OUTPUT_DIR" ]; then
    umtk_missing_refs=()
    while IFS= read -r ref; do
        [ -z "$ref" ] && continue
        [ -f "$UMTK_OUTPUT_DIR/$ref" ] || umtk_missing_refs+=("$ref")
    done < <(grep -oE '/umtk/[A-Za-z0-9_.-]+\.yml' "$KOMETA_CONFIG/config.yml" 2>/dev/null | sed 's|^/umtk/||' | sort -u)

    umtk_invalid=()
    for overlay_file in "$UMTK_OUTPUT_DIR"/*_OVERLAYS.yml; do
        [ -e "$overlay_file" ] || continue
        umtk_overlay_is_valid "$overlay_file" || umtk_invalid+=("$(basename "$overlay_file")")
    done

    if [ ${#umtk_invalid[@]} -gt 0 ]; then
        echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: ${#umtk_invalid[@]} unloadable UMTK overlay file(s), running fix-umtk-overlays.sh" >> "$LOG_FILE"
        # Run through bash: the scripts live on an SMB share where Windows edits
        # drop the execute bit, which silently broke this repair in the past.
        bash "$SCRIPTS_DIR/fix-umtk-overlays.sh" -q >/dev/null 2>&1
        still_invalid=()
        for name in "${umtk_invalid[@]}"; do
            umtk_overlay_is_valid "$UMTK_OUTPUT_DIR/$name" || still_invalid+=("$name")
        done
        if [ ${#still_invalid[@]} -gt 0 ]; then
            WARNINGS+=("UMTK overlay file(s) still unloadable after auto-repair: ${still_invalid[*]}")
        else
            WARNINGS+=("UMTK overlay file(s) were unloadable (would break the Kometa run) and were auto-repaired: ${umtk_invalid[*]}")
        fi
    fi

    if [ ${#umtk_missing_refs[@]} -gt 0 ]; then
        WARNINGS+=("Kometa config references missing UMTK overlay file(s): ${umtk_missing_refs[*]}")
    fi
fi

# Check Kometa last run (should have run within threshold) & hung execution recovery
if [ -f "$KOMETA_CONFIG/logs/meta.log" ]; then
    kometa_age=$(find "$KOMETA_CONFIG/logs/meta.log" -mmin -$THRESH_TASK_STALE_MIN 2>/dev/null | head -1)
    if [ -z "$kometa_age" ]; then
        WARNINGS+=("Kometa has not run in over 26 hours")
    fi

    # Check for hung/stalled active run (> 45m idle without 'Finished' status)
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^kometa$"; then
        if ! tail -n 20 "$KOMETA_CONFIG/logs/meta.log" 2>/dev/null | grep -q "Finished"; then
            log_mtime=$(stat -c %Y "$KOMETA_CONFIG/logs/meta.log" 2>/dev/null || echo 0)
            now_ts=$(date +%s)
            log_idle_min=$(( (now_ts - log_mtime) / 60 ))
            if [ "$log_idle_min" -gt 45 ]; then
                echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: Kometa run stalled for ${log_idle_min}m without completion, restarting container" >> "$LOG_FILE"
                docker restart kometa >/dev/null 2>&1
                WARNINGS+=("Kometa was hung in an incomplete run (idle ${log_idle_min}m) and was auto-restarted")
            fi
        fi
    fi
else
    WARNINGS+=("Kometa log file not found")
fi

# Check Floppy container is running
floppy_status=$(docker inspect --format='{{.State.Status}}' floppy 2>/dev/null || echo "not found")
if [ "$floppy_status" != "running" ]; then
    ISSUES+=("Floppy container is not running (status: $floppy_status)")
fi

# Check webhook endpoints are reachable
# Floppy (local — root URL returns 200 after redirect)
floppy_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:8000/" 2>/dev/null)
if [ -z "$floppy_http" ] || [ "${floppy_http:0:1}" = "5" ] || [ "$floppy_http" = "000" ]; then
    ISSUES+=("Floppy web UI unreachable (HTTP $floppy_http)")
fi

# Simkl (external — verify API host responds, only if internet is online)
if [ "$has_internet" = true ]; then
    simkl_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 --retry 1 --retry-delay 1 -L "https://api.simkl.com" 2>/dev/null)
    if [ -z "$simkl_http" ] || [ "${simkl_http:0:1}" = "5" ] || [ "$simkl_http" = "000" ]; then
        WARNINGS+=("Simkl API unreachable (HTTP $simkl_http)")
    fi
fi

# Check AURA (MediUX artwork sync)
aura_status=$(docker inspect --format='{{.State.Status}}' aura 2>/dev/null || echo "not found")
if [ "$aura_status" != "running" ]; then
    ISSUES+=("AURA container is not running (status: $aura_status)")
else
    aura_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:3000/" 2>/dev/null)
    if [ "$aura_http" != "200" ]; then
        ISSUES+=("AURA web UI unreachable at http://localhost:3000 (HTTP $aura_http)")
    elif timeout 15 docker logs aura --tail 50 2>&1 | grep -q "adding onboarding routes only" && ! timeout 15 docker logs aura --tail 50 2>&1 | grep -q "adding full routes"; then
        ISSUES+=("AURA is stuck in degraded onboarding mode (database not initialized)")
    elif timeout 15 docker logs aura --tail 50 2>&1 | grep -Eq "Failed to unmarshal|cannot parse.*Z07:00"; then
        ISSUES+=("AURA cron jobs failing due to database unmarshal/timestamp parsing error")
    fi

    # Check for stuck processing queue jobs in AURA database (> 60 minutes)
    AURA_DB="$HOME/docker/aura/config/AURA.db"
    if [ -f "$AURA_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
        stuck_aura_jobs=$(sqlite3 "$AURA_DB" "SELECT count(*) FROM DownloadQueueJobs WHERE status='processing' AND datetime(started_at) < datetime('now', '-60 minutes');" 2>/dev/null || echo 0)
        if [ "$stuck_aura_jobs" -gt 0 ]; then
            sqlite3 "$AURA_DB" "UPDATE DownloadQueueJobs SET status='failed', error_message='Auto-recovered by healthcheck (stuck >60m)' WHERE status='processing' AND datetime(started_at) < datetime('now', '-60 minutes');" 2>/dev/null
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: unblocked $stuck_aura_jobs stuck AURA download queue job(s)" >> "$LOG_FILE"
            WARNINGS+=("AURA had $stuck_aura_jobs stuck download job(s) in queue (auto-unblocked)")
        fi

        # Check for invalid timestamps missing timezone in AURA database (and auto-heal)
        invalid_aura_dates=$(sqlite3 "$AURA_DB" "SELECT (SELECT count(*) FROM SavedItems WHERE length(last_downloaded)=19) + (SELECT count(*) FROM PosterSets WHERE (length(date_created)=19) OR (length(date_updated)=19));" 2>/dev/null || echo 0)
        if [ "$invalid_aura_dates" -gt 0 ]; then
            sqlite3 "$AURA_DB" "
                UPDATE SavedItems SET last_downloaded = last_downloaded || '+00:00' WHERE length(last_downloaded) = 19;
                UPDATE ImageFiles SET image_last_updated = image_last_updated || '+00:00' WHERE length(image_last_updated) = 19;
                UPDATE PosterSets SET date_created = date_created || '+00:00' WHERE length(date_created) = 19;
                UPDATE PosterSets SET date_updated = date_updated || '+00:00' WHERE length(date_updated) = 19;
            " 2>/dev/null
            WARNINGS+=("AURA database had $invalid_aura_dates un-offset timestamps (auto-healed)")
        fi
    fi
fi

# --- Emergency Auto-Reboot Engine (Guarded Last Resort) ---
REBOOT_COUNTER_FILE="$LOG_DIR/healthcheck/.reboot_strike_count"
REBOOT_COOLDOWN_FILE="$LOG_DIR/healthcheck/.last_auto_reboot"
REBOOT_COOLDOWN_SEC=$((48 * 3600))  # 48-hour cooldown

needs_emergency_reboot=false
reboot_reason=""

for issue in "${ISSUES[@]}"; do
    if [[ "$issue" == *"No internet connectivity"* ]]; then
        needs_emergency_reboot=true
        reboot_reason="Persistent network/internet connectivity failure"
        break
    elif [[ "$issue" == *"Service $PLEX_SERVICE is down"* ]] || [[ "$issue" == *"auto-restart failed"* ]]; then
        needs_emergency_reboot=true
        reboot_reason="Unrecoverable service failure ($issue)"
        break
    fi
done

if [ "$needs_emergency_reboot" = true ]; then
    strikes=1
    if [ -f "$REBOOT_COUNTER_FILE" ]; then
        prev_strikes=$(cat "$REBOOT_COUNTER_FILE" 2>/dev/null || echo 0)
        strikes=$((prev_strikes + 1))
    fi
    echo "$strikes" > "$REBOOT_COUNTER_FILE"
    echo "[$(date +%Y-%m-%d\ %H:%M)] EMERGENCY REBOOT MONITOR: Strike $strikes/5 for $reboot_reason" >> "$LOG_FILE"

    if [ "$strikes" -ge 5 ]; then
        last_reboot=0
        [ -f "$REBOOT_COOLDOWN_FILE" ] && last_reboot=$(cat "$REBOOT_COOLDOWN_FILE" 2>/dev/null || echo 0)
        now_ts=$(date +%s)
        time_since_reboot=$((now_ts - last_reboot))

        if [ "$time_since_reboot" -ge "$REBOOT_COOLDOWN_SEC" ]; then
            # Guard: Check active Plex streaming sessions before rebooting
            active_streams=0
            if [ -n "$PLEX_TOKEN" ]; then
                sessions_xml=$(curl -s --max-time 3 "$PLEX_URL/status/sessions?X-Plex-Token=$PLEX_TOKEN" 2>/dev/null)
                if [ -n "$sessions_xml" ]; then
                    active_streams=$(echo "$sessions_xml" | grep -o '<MediaContainer size="[0-9]*"' | grep -o '[0-9]*' | tail -1 || echo 0)
                fi
            fi

            if [ "${active_streams:-0}" -gt 0 ]; then
                echo "[$(date +%Y-%m-%d\ %H:%M)] EMERGENCY REBOOT: Postponed ($active_streams active Plex stream(s) in progress)" >> "$LOG_FILE"
                WARNINGS+=("Emergency reboot postponed ($active_streams active Plex stream(s) in progress)")
            else
                echo "[$(date +%Y-%m-%d\ %H:%M)] EMERGENCY REBOOT: 5/5 strikes reached! Initiating reboot for: $reboot_reason" >> "$LOG_FILE"
                echo "$now_ts" > "$REBOOT_COOLDOWN_FILE"
                rm -f "$REBOOT_COUNTER_FILE"
                discord_notify "error" "🚨 Emergency Auto-Reboot Triggered" "Server has experienced $reboot_reason across 5 consecutive health checks (2.5 hours). Initiating guarded emergency reboot..."
                sleep 2
                sudo reboot
                exit 0
            fi
        else
            hours_left=$(( (REBOOT_COOLDOWN_SEC - time_since_reboot) / 3600 ))
            echo "[$(date +%Y-%m-%d\ %H:%M)] EMERGENCY REBOOT: 5/5 strikes reached but 48h cooldown active (${hours_left}h remaining)" >> "$LOG_FILE"
        fi
    fi
else
    # Issues resolved or not eligible — clear strike counter
    rm -f "$REBOOT_COUNTER_FILE"
fi

# --- Report results ---

# Build current issues fingerprint (sorted, one per line)
CURRENT_FINGERPRINT=$(printf '%s\n' "${ISSUES[@]}" | sort)

# Load previous alert fingerprint
PREV_FINGERPRINT=""
[ -f "$LAST_ALERT_FILE" ] && PREV_FINGERPRINT=$(cat "$LAST_ALERT_FILE")

if [ ${#ISSUES[@]} -gt 0 ]; then
    # Only alert if issues changed (prevents repeated alerts for same problem)
    if [ "$CURRENT_FINGERPRINT" != "$PREV_FINGERPRINT" ]; then
        desc=""
        for issue in "${ISSUES[@]}"; do
            desc+="• $issue"$'\n'
        done
        for warn in "${WARNINGS[@]}"; do
            desc+="• ⚠ $warn"$'\n'
        done
        # Build a short summary for the title (e.g. "sonarr, disk, temp")
        title_summary=$(printf '%s\n' "${ISSUES[@]}" "${WARNINGS[@]}" | sed 's/Service \([^ ]*\).*/\1/; s/Container \([^ ]*\).*/\1/; s/.*disk.*/disk/i; s/.*memory.*/memory/i; s/.*temperature.*/temp/i; s/.*has not run.*/stale task/i' | sort -u | paste -sd', ')
        discord_notify "error" "❌ Health Check — $title_summary" "$desc"
    fi
    # Save current issues
    printf '%s' "$CURRENT_FINGERPRINT" > "$LAST_ALERT_FILE"
    # Log failure
    echo "[$(date +%Y-%m-%d\ %H:%M)] FAIL (${#ISSUES[@]} issues): $(IFS=', '; echo "${ISSUES[*]}")" >> "$LOG_FILE"
    exit 1
fi

# Check for warnings only (no critical issues)
if [ ${#WARNINGS[@]} -gt 0 ]; then
    CURRENT_FINGERPRINT=$(printf '%s\n' "${WARNINGS[@]}" | sort)
    if [ "$CURRENT_FINGERPRINT" != "$PREV_FINGERPRINT" ]; then
        desc=""
        for warn in "${WARNINGS[@]}"; do
            desc+="• $warn"$'\n'
        done
        discord_notify "warning" "⚠️ Health Check — warnings" "$desc"
    fi
    printf '%s' "$CURRENT_FINGERPRINT" > "$LAST_ALERT_FILE"
    echo "[$(date +%Y-%m-%d\ %H:%M)] WARN (${#WARNINGS[@]} warnings): $(IFS=', '; echo "${WARNINGS[*]}")" >> "$LOG_FILE"
    exit 0
fi

# All clear — check if we're recovering from a previous failure
if [ -n "$PREV_FINGERPRINT" ]; then
    desc=""
    while IFS= read -r prev_issue; do
        [ -n "$prev_issue" ] && desc+="• ~~$prev_issue~~"$'\n'
    done <<< "$PREV_FINGERPRINT"
    discord_notify "success" "✅ All Issues Resolved" "$desc"
    rm -f "$LAST_ALERT_FILE"
fi

# Healthy — single heartbeat line
echo "[$(date +%Y-%m-%d\ %H:%M)] OK" >> "$LOG_FILE"
exit 0
