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
Plex connectivity, remote access & smart-filter server ids, API endpoints,
and scheduled task recency.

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
# piboard-api (and friends) live in the user manager, which the system manager
# knows nothing about, so resolve both scopes before declaring a service down.
service_is_active() {
    local unit="$1"
    systemctl is-active --quiet "$unit" 2>/dev/null && return 0
    if [ "$(systemctl --user show -p LoadState --value "$unit" 2>/dev/null)" = "loaded" ]; then
        systemctl --user is-active --quiet "$unit" 2>/dev/null && return 0
    fi
    return 1
}

for service in "$PLEX_SERVICE" "${ARR_SERVICES[@]}"; do
    # netbird has dedicated auto-start/auto-reconnect handling below
    [[ "$service" == "netbird" ]] && continue
    if ! service_is_active "$service"; then
        ISSUES+=("Service $service is down")
        [[ "$service" == "$PLEX_SERVICE" ]] && PLEX_DOWN=true
    fi
done

# NetBird healthy = service active AND management connection up
# The agent answers status queries on a root-only socket, so a run as the
# unprivileged cron user returns an empty state; use passwordless sudo for reads.
NB_SUDO=""
if [ "$(id -u)" -ne 0 ] && sudo -n true >/dev/null 2>&1; then
    NB_SUDO="sudo -n"
fi

netbird_connected() {
    command -v netbird >/dev/null 2>&1 || return 1
    local out
    out=$(timeout 10 $NB_SUDO netbird status --json 2>/dev/null) || return 1
    [ -n "$out" ] || return 1
    [ "$(jq -r 'if ((.management.connected // .Management.Connected) == true) then "yes" else "no" end' <<<"$out" 2>/dev/null)" = "yes" ]
}

# --- NetBird control-plane DNS (runs BEFORE the connect check) --------------
# The agent resolves its management/signal/relay names itself. Missing from
# /etc/hosts, it falls through to public DNS, dials the WAN IP and dies with
# "no route to host" - and a restart then loops forever without touching the
# cause (2026-12-05 and 2026-12-10: 24+ pointless restart cycles). Assert the
# resolution first, restore the /etc/hosts line, then judge the connection.
NB_DNS_BROKEN=false
NB_DNS_BAD=""
NB_DNS_GOOD=""

hosts_maps() {   # hosts_maps <ip> <name> - does /etc/hosts hold that exact pair?
    awk -v want_ip="$1" -v want_name="$2" '
        { ip = $1
          for (i = 2; i <= NF; i++) {
              if ($i ~ /^#/) break
              if ($i == want_name && ip == want_ip) { found = 1; exit }
          } }
        END { exit !found }' /etc/hosts
}

resolves_to() { # resolves_to <name> - first IPv4 answer, empty when NSS fails
    getent ahostsv4 "$1" 2>/dev/null | awk 'NR == 1 { print $1 }'
}

if [ ${#NETBIRD_CONTROL_DNS[@]} -gt 0 ] && command -v netbird >/dev/null 2>&1; then
    nb_added=()
    nb_stale=()
    for nb_entry in "${NETBIRD_CONTROL_DNS[@]}"; do
        IFS='|' read -r nb_name nb_ip <<< "$nb_entry"
        if [ -z "$nb_name" ] || [ -z "$nb_ip" ]; then continue; fi
        # config is trusted, but never hand unvalidated text to tee
        if ! [[ $nb_name =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
            WARNINGS+=("netbird_control_dns: '$nb_name' is not a valid hostname")
            continue
        fi
        if ! [[ $nb_ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
            WARNINGS+=("netbird_control_dns: '$nb_ip' is not a valid IPv4 address")
            continue
        fi

        nb_got=$(resolves_to "$nb_name")
        if [ "$nb_got" = "$nb_ip" ]; then continue; fi

        if hosts_maps "$nb_ip" "$nb_name"; then
            # /etc/hosts is correct, NSS still disagrees -> stale cache, no write
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: stale DNS cache for $nb_name (got ${nb_got:-nothing}, expected $nb_ip)" >> "$LOG_FILE"
            sudo -n resolvectl flush-caches >/dev/null 2>&1 \
                || sudo -n systemd-resolve --flush-caches >/dev/null 2>&1 || true
            sleep 1
            nb_got=$(resolves_to "$nb_name")
            if [ "$nb_got" = "$nb_ip" ]; then continue; fi
            nb_stale+=("$nb_name -> ${nb_got:-nothing} (expected $nb_ip)")
            NB_DNS_BROKEN=true; NB_DNS_BAD="${nb_got:-unresolvable}"; NB_DNS_GOOD="$nb_ip"
            continue
        fi

        echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: $nb_name resolves to ${nb_got:-nothing} (expected $nb_ip), appending /etc/hosts entry" >> "$LOG_FILE"
        if printf '%s %s\n' "$nb_ip" "$nb_name" | sudo -n tee -a /etc/hosts >/dev/null 2>&1; then
            nb_added+=("$nb_name")
        else
            WARNINGS+=("$nb_name is not in /etc/hosts and the entry could not be written (sudo)")
            NB_DNS_BROKEN=true; NB_DNS_BAD="${nb_got:-unresolvable}"; NB_DNS_GOOD="$nb_ip"
        fi
    done

    if [ ${#nb_added[@]} -gt 0 ]; then
        sudo -n resolvectl flush-caches >/dev/null 2>&1 \
            || sudo -n systemd-resolve --flush-caches >/dev/null 2>&1 || true
        sleep 1
        nb_lost=()
        for nb_name in "${nb_added[@]}"; do
            nb_ip=""
            for nb_entry in "${NETBIRD_CONTROL_DNS[@]}"; do
                IFS='|' read -r nb_n nb_i <<< "$nb_entry"
                if [ "$nb_n" = "$nb_name" ]; then nb_ip="$nb_i"; fi
            done
            nb_got=$(resolves_to "$nb_name")
            if [ "$nb_got" != "$nb_ip" ]; then
                nb_lost+=("$nb_name -> ${nb_got:-nothing} (expected $nb_ip)")
                NB_DNS_BROKEN=true; NB_DNS_BAD="${nb_got:-unresolvable}"; NB_DNS_GOOD="$nb_ip"
            fi
        done
        if [ ${#nb_lost[@]} -eq 0 ]; then
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: /etc/hosts restored ${nb_added[*]}" >> "$LOG_FILE"
            WARNINGS+=("Control-plane DNS was pointing at the public IP (${nb_added[*]}) and has been restored in /etc/hosts")
        else
            ISSUES+=("NetBird control-plane DNS is wrong: ${nb_lost[*]} - the agent cannot reach the control plane this way")
        fi
    fi
    if [ ${#nb_stale[@]} -gt 0 ]; then
        ISSUES+=("NetBird control-plane DNS is wrong: ${nb_stale[*]} - the agent cannot reach the control plane this way")
    fi
fi

# Check NetBird (remote access mesh VPN & auto-reconnect)
if ! command -v netbird >/dev/null 2>&1; then
    WARNINGS+=("NetBird agent not installed — remote access unavailable (https://pkgs.netbird.io/install.sh)")
elif ! systemctl is-active --quiet netbird 2>/dev/null; then
    echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-START: netbird inactive, starting service" >> "$LOG_FILE"
    sudo systemctl start netbird 2>/dev/null
    sleep 2
    if ! systemctl is-active --quiet netbird 2>/dev/null; then
        WARNINGS+=("NetBird (netbird) is not running — remote access unavailable")
    fi
elif ! netbird_connected; then
    # A wrong control-plane address is not a service fault: restarting burned
    # 24+ cycles on 2026-12-05 and again on 2026-12-10 because the agent kept
    # resolving the name to the public IP. Skip the restart while DNS is wrong;
    # the DNS finding above is the actionable cause. A healed /etc/hosts keeps
    # NB_DNS_BROKEN=false, so the normal restart path still runs and recovers.
    if [ "$NB_DNS_BROKEN" = true ]; then
        echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RECONNECT: skipped, control-plane DNS resolved to $NB_DNS_BAD instead of $NB_DNS_GOOD" >> "$LOG_FILE"
    else
        echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RECONNECT: netbird not connected, restarting service" >> "$LOG_FILE"
        sudo systemctl restart netbird 2>/dev/null
        sleep 5
        if ! netbird_connected; then
            WARNINGS+=("NetBird is running but not connected (may need re-auth: sudo netbird up)")
        else
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RECONNECT: netbird recovered successfully" >> "$LOG_FILE"
            WARNINGS+=("NetBird connection was stalled and was auto-reconnected")
        fi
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
        # Attempt auto-restart via compose. Project dir and service name are read
        # from the container's own compose labels, so multi-container stacks
        # (NetBird, Smart Home, Floppy Redis) and stacks whose directory differs
        # from the container name (homeboard) need no per-container mapping here.
        compose_dir=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$container" 2>/dev/null)
        compose_service=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$container" 2>/dev/null)
        # Containers created outside compose carry no labels — fall back to convention
        [ -n "$compose_dir" ] || compose_dir="$HOME/docker/$container"
        [ -n "$compose_service" ] || compose_service="$container"
        if [ -f "$compose_dir/docker-compose.yml" ]; then
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-RESTART: attempting $container" >> "$LOG_FILE"
            docker compose -f "$compose_dir/docker-compose.yml" up -d "$compose_service" >/dev/null 2>&1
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
    elif [ "$media_usage" -gt "$THRESH_DISK_MEDIA_WARN" ]; then
        WARNINGS+=("Media drive at ${media_usage}% (${THRESH_DISK_MEDIA_CRITICAL}% critical)")
    fi
else
    ISSUES+=("Media drive $MEDIA_MOUNT not mounted (auto-mount failed)")
fi

# Check disk health (SMART). The library lives on a single USB HDD with no RAID
# and no redundancy; USB bridges need the SAT translation layer, and smartctl
# requires root — felix has passwordless sudo, so -n never blocks under cron.
SMART_DEVICE="${SMART_DEVICE:-/dev/sda}"
if command -v smartctl >/dev/null 2>&1 && [ -b "$SMART_DEVICE" ]; then
    smart_json=$(sudo -n timeout 10 smartctl -j -H -A -d sat "$SMART_DEVICE" 2>/dev/null)
    if [ -n "$smart_json" ]; then
        smart_passed=$(echo "$smart_json" | jq -r '.smart_status.passed // empty' 2>/dev/null)
        smart_temp=$(echo "$smart_json" | jq -r '.temperature.current // empty' 2>/dev/null)
        # Attributes 5 (reallocated) and 197 (pending) are the early failure signs
        smart_reallocated=$(echo "$smart_json" | jq -r '[.ata_smart_attributes.table[]? | select(.id == 5) | .raw.value] | first // 0' 2>/dev/null)
        smart_pending=$(echo "$smart_json" | jq -r '[.ata_smart_attributes.table[]? | select(.id == 197) | .raw.value] | first // 0' 2>/dev/null)

        if [ "$smart_passed" = "false" ]; then
            ISSUES+=("Media drive SMART health FAILED ($SMART_DEVICE — replace the disk and restore from backup)")
        fi
        if [ "${smart_reallocated:-0}" -gt 0 ] 2>/dev/null; then
            WARNINGS+=("Media drive has ${smart_reallocated} reallocated sector(s)")
        fi
        if [ "${smart_pending:-0}" -gt 0 ] 2>/dev/null; then
            WARNINGS+=("Media drive has ${smart_pending} pending (unstable) sector(s)")
        fi
        if [ -n "$smart_temp" ] && [ "$smart_temp" -gt "$THRESH_SMART_TEMP_WARN" ] 2>/dev/null; then
            WARNINGS+=("Media drive temperature at ${smart_temp}°C")
        fi
    fi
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

# Check Plex remote access (external reachability via the forwarded port). The
# /myplex/account endpoint reports the mapping Plex.tv sees for this server; an
# empty mappingError is the "fully accessible outside your network" state, while
# a non-empty value (e.g. "unreachable", "not_mapped") means remote clients
# cannot connect through the forwarded port.
if [ "$PLEX_DOWN" = false ] && [ -n "$PLEX_TOKEN" ]; then
    plex_remote=$(curl -s --max-time 8 -H "X-Plex-Token: $PLEX_TOKEN" -H "Accept: application/json" "$PLEX_URL/myplex/account" 2>/dev/null)
    mapping_error=$(echo "$plex_remote" | jq -r '.MyPlex.mappingError // empty' 2>/dev/null)
    mapping_state=$(echo "$plex_remote" | jq -r '.MyPlex.mappingState // empty' 2>/dev/null)
    if [ -z "$plex_remote" ]; then
        WARNINGS+=("Plex remote access status could not be determined (myplex API unreachable)")
    elif [ -n "$mapping_error" ]; then
        ISSUES+=("Plex remote access unreachable from outside (mappingError: $mapping_error)")
    elif [ "$mapping_state" != "mapped" ]; then
        WARNINGS+=("Plex remote access not mapped (mappingState: ${mapping_state:-unknown})")
    fi
fi

# --- Smart filter server-id guard --------------------------------------------
# A smart collection or playlist stores its filter as one absolute URI,
# server://<machineIdentifier>/com.plexapp.plugins.library/... — Plex resolves it
# only while that id is its own. When the id is regenerated (restore, reinstall,
# container re-created without its config volume) every older filter keeps the
# stale id: childCount still looks healthy, /children resolves nothing and the
# Home row silently disappears (2026-11-22: New Movies, Older Movies Added, … plus
# six TV collections). Kometa never notices — it compares only the query part — so
# assert the prefix here. Repair: plex-smart-filter-repair.py --apply, then restart
# Plex so the cached hubs rebuild.
if [ "$PLEX_DOWN" = false ] && [ -n "$PLEX_TOKEN" ]; then
    plex_machine_id=$(curl -s --max-time 8 -H "X-Plex-Token: $PLEX_TOKEN" -H "Accept: application/json" \
        "$PLEX_URL/identity" 2>/dev/null | jq -r '.MediaContainer.machineIdentifier // empty' 2>/dev/null)
    if [ -z "$plex_machine_id" ]; then
        WARNINGS+=("Plex machineIdentifier could not be read (smart filter guard skipped)")
    else
        stale_filters=()
        plex_section_keys=$(curl -s --max-time 10 -H "X-Plex-Token: $PLEX_TOKEN" -H "Accept: application/json" \
            "$PLEX_URL/library/sections" 2>/dev/null \
            | jq -r '.MediaContainer.Directory[]? | select(.type == "movie" or .type == "show") | .key' 2>/dev/null)
        if [ -z "$plex_section_keys" ]; then
            WARNINGS+=("Smart filter guard could not list Plex library sections (collections unchecked)")
        fi
        filter_sources=()
        for plex_section in $plex_section_keys; do
            filter_sources+=("collections:$plex_section")
        done
        filter_sources+=("playlists:")
        for filter_source in "${filter_sources[@]}"; do
            filter_kind="${filter_source%%:*}"
            filter_section="${filter_source##*:}"
            if [ "$filter_kind" = "collections" ]; then
                filter_path="/library/sections/$filter_section/collections"
            else
                filter_path="/playlists?playlistType=smart"
            fi
            filter_body=$(curl -s --max-time 15 -H "X-Plex-Token: $PLEX_TOKEN" -H "Accept: application/json" \
                "$PLEX_URL$filter_path" 2>/dev/null)
            if [ -z "$filter_body" ] || ! jq -e '.MediaContainer' >/dev/null 2>&1 <<<"$filter_body"; then
                WARNINGS+=("Smart filter guard could not read $filter_path from Plex")
                continue
            fi
            while IFS=$'\t' read -r filter_title filter_stale_id; do
                [ -n "$filter_stale_id" ] || continue
                if [ "$filter_kind" = "collections" ]; then
                    stale_filters+=("collection (section $filter_section) '$filter_title' -> ${filter_stale_id:0:8}")
                else
                    stale_filters+=("playlist '$filter_title' -> ${filter_stale_id:0:8}")
                fi
            done < <(jq -r --arg current "$plex_machine_id" '
                .MediaContainer.Metadata[]?
                | select((.content // "") | startswith("server://"))
                | select((.content | split("/")[2]) != $current)
                | "\(.title)\t\(.content | split("/")[2])"' <<<"$filter_body" 2>/dev/null)
        done
        if [ ${#stale_filters[@]} -gt 0 ]; then
            ISSUES+=("${#stale_filters[@]} smart filter(s) point at a stale Plex server id - their Home rows stay empty (run plex-smart-filter-repair.py --apply)")
            {
                echo "[$(date +%Y-%m-%d\ %H:%M)] STALE-FILTER: current id $plex_machine_id, ${#stale_filters[@]} filter(s) on another id:"
                printf '  %s\n' "${stale_filters[@]}"
            } >> "$LOG_FILE"
        fi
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

# Check HTTP endpoints from config.yml (services.http_probes) instead of hardcoding
# one block per container. Each entry is "name|url|codes|severity|gate|origin";
# a container-gated probe is skipped while that container is not running (the
# container loop above already reports the outage).
if [ ${#SERVICES_HTTP_PROBES[@]} -gt 0 ]; then
    running_containers=$(docker ps --format '{{.Names}}' 2>/dev/null)
    for probe in "${SERVICES_HTTP_PROBES[@]}"; do
        IFS='|' read -r probe_name probe_url probe_codes probe_level probe_gate _probe_origin <<< "$probe"
        [ -z "$probe_name" ] && continue

        if [[ "$probe_gate" == container:* ]]; then
            gate_container="${probe_gate#container:}"
            grep -qx "$gate_container" <<< "$running_containers" || continue
        fi

        probe_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "$probe_url" 2>/dev/null)
        probe_ok=false
        IFS=',' read -r -a accepted_codes <<< "${probe_codes:-200}"
        for accepted in "${accepted_codes[@]}"; do
            [ "$probe_code" = "$accepted" ] && probe_ok=true && break
        done

        if [ "$probe_ok" = false ]; then
            if [ "$probe_level" = "warning" ]; then
                WARNINGS+=("$probe_name not responding at $probe_url (HTTP $probe_code)")
            else
                ISSUES+=("$probe_name not responding at $probe_url (HTTP $probe_code)")
            fi
        fi
    done
fi

# --- LAN DNS resolver ---
# The adguardhome HTTP probe only proves the web UI answers. If the resolver
# listener (:53) dies, every LAN client loses *.felix-ho.de while the UI keeps
# returning 200. Ask the resolver itself, and require a real A answer: the
# wildcard CNAME alone answers even when the per-host rewrite is gone.
if [ -n "${DNS_RESOLVER:-}" ]; then
    if ! command -v dig >/dev/null 2>&1; then
        WARNINGS+=("dig is missing — LAN DNS resolver $DNS_RESOLVER could not be verified")
    else
        dns_answer=$(dig +short +time=3 +tries=1 "@$DNS_RESOLVER" "$DNS_TEST_NAME" A 2>/dev/null \
            | grep -E '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' | head -1)
        if [ -z "$dns_answer" ]; then
            WARNINGS+=("LAN DNS resolver $DNS_RESOLVER returned no A record for $DNS_TEST_NAME (port 53)")
        elif [ -n "${DNS_EXPECT:-}" ] && [ "$dns_answer" != "$DNS_EXPECT" ]; then
            WARNINGS+=("LAN DNS resolver $DNS_RESOLVER resolves $DNS_TEST_NAME to $dns_answer (expected $DNS_EXPECT)")
        fi
    fi
fi

# --- UPnP port forwards (Plex remote access & NetBird control plane) ---
# The FRITZ!Box silently drops UPnP-created mappings when its IGD reconnects
# (2026-12-10 02:19 wiped 32400/tcp, 443/tcp and 3478/udp at once), which killed
# Plex remote access and the mesh control plane while every LAN/mesh check stayed
# green. netbird-upnp.timer re-asserts them every 15 min; verify here and heal
# through that same unit, so a refused mapping escalates instead of failing
# silently inside a oneshot.
if [ ${#UPNP_FORWARDS[@]} -gt 0 ]; then
    if ! command -v upnpc >/dev/null 2>&1; then
        WARNINGS+=("upnpc is missing — UPnP port forwards could not be verified")
    else
        upnp_snapshot() { timeout 15 upnpc -l 2>/dev/null; }

        # A populated table means the IGD answered and simply lacks our
        # entries (a refusal); an empty table means discovery itself failed
        # (UPnP disabled on the box, IGD gone) - different message, different
        # severity, and nothing a re-add can fix.
        upnp_sees_igd() { grep -qE '^ [0-9]+ (TCP|UDP)' <<< "${1:-}"; }

        # Print "<port>/<proto> " for every configured forward the router lacks
        upnp_missing_forwards() {
            local snapshot="$1" entry proto port client
            for entry in "${UPNP_FORWARDS[@]}"; do
                IFS='|' read -r proto port client <<< "$entry"
                [ -z "$proto" ] && continue
                grep -qiE "[[:space:]]${proto}[[:space:]]+${port}->${client}:${port}[[:space:]]" <<< "$snapshot" \
                    || printf '%s/%s ' "$port" "${proto,,}"
            done
        }

        upnp_missing=$(upnp_missing_forwards "$(upnp_snapshot)")

        if [ -n "$upnp_missing" ]; then
            echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: UPnP forwards missing (${upnp_missing% }), running $UPNP_HEAL_UNIT" >> "$LOG_FILE"
            sudo systemctl start "$UPNP_HEAL_UNIT" 2>/dev/null
            sleep 5
            upnp_after=$(upnp_snapshot)
            upnp_missing=$(upnp_missing_forwards "$upnp_after")

            # A stopped timer, a masked unit or a renamed oneshot must not block
            # the heal: re-add whatever is still absent directly, so this check
            # stands on its own and never depends on the timer being armed.
            # Never require a populated table here: right after an IGD reconnect the
            # box may report none of ours (that IS the wipe). upnpc fails fast when
            # the IGD is truly gone, and the recheck below still decides.
            if [ -n "$upnp_missing" ]; then
                echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: still missing (${upnp_missing% }), re-adding directly with upnpc" >> "$LOG_FILE"
                for upnp_entry in "${UPNP_FORWARDS[@]}"; do
                    IFS='|' read -r upnp_proto upnp_port upnp_client <<< "$upnp_entry"
                    [ -z "$upnp_proto" ] && continue
                    grep -qiE "[[:space:]]${upnp_proto}[[:space:]]+${upnp_port}->${upnp_client}:${upnp_port}[[:space:]]" <<< "$upnp_after" && continue
                    timeout 20 upnpc -a "$upnp_client" "$upnp_port" "$upnp_port" "${upnp_proto^^}" 0 >/dev/null 2>&1 || true
                done
                upnp_after=$(upnp_snapshot)
                upnp_missing=$(upnp_missing_forwards "$upnp_after")
            fi

            if [ -n "$upnp_missing" ]; then
                if ! upnp_sees_igd "$upnp_after"; then
                    WARNINGS+=("No IGD mappings visible at all — UPnP may be disabled on the FRITZ!Box; ${upnp_missing% } are not forwarded")
                else
                    ISSUES+=("UPnP forwards missing: ${upnp_missing% } — router refused the mapping (UPnP still allowed on the FRITZ!Box?)")
                fi
            else
                echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: UPnP forwards restored by $UPNP_HEAL_UNIT" >> "$LOG_FILE"
                WARNINGS+=("UPnP port forwards were wiped and have been auto-restored")
            fi
        fi

        # The healer must stay armed, otherwise a wipe silently expires.
        if [ "${UPNP_HEAL_UNIT##*.}" = "service" ]; then
            upnp_timer="${UPNP_HEAL_UNIT%.service}.timer"
            systemctl is-enabled --quiet "$upnp_timer" 2>/dev/null \
                || WARNINGS+=("$upnp_timer is not enabled — a wipe is only repaired by the 30-min healthcheck run, not every 15 min")
        fi
    fi
fi

# AdGuard Home on lumos is covered by the services.http_probes loop above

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
    umtk_fresh=()
    for overlay_file in "$UMTK_OUTPUT_DIR"/*_OVERLAYS.yml; do
        [ -e "$overlay_file" ] || continue
        umtk_overlay_is_valid "$overlay_file" && continue
        # UMTK rewrites the YMLs at 02:00 and 16:00 Berlin and fix-umtk-overlays.sh
        # follows five minutes later (cron `5 1 * * *` / `5 15 * * *` UTC). A file
        # that is still empty inside that window is the sanitiser's job, not a fault:
        # reporting it made this 30-minute check race the UMTK run and log a false
        # "auto-repaired" warning. Anything older than the grace period is repaired here.
        if [ -n "$(find "$overlay_file" -mmin -"$UMTK_OVERLAY_GRACE_MIN" 2>/dev/null)" ]; then
            umtk_fresh+=("$(basename "$overlay_file")")
            continue
        fi
        umtk_invalid+=("$(basename "$overlay_file")")
    done

    if [ ${#umtk_fresh[@]} -gt 0 ]; then
        echo "[$(date +%Y-%m-%d\ %H:%M)] DEFER: ${#umtk_fresh[@]} freshly written UMTK overlay file(s) not loadable yet (${umtk_fresh[*]}) — fix-umtk-overlays.sh runs 5 min after UMTK" >> "$LOG_FILE"
    fi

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

    # Check for hung/stalled active run (> 45m idle without completion).
    # A library run ends on "Finished"; a standalone `kometa.py --validate` run
    # also rotates meta.log but ends on the validation report, never "Finished".
    # Both are terminal states - treating a validate log as wedged made this check
    # restart kometa every 30m for two days (2026-12-13..15), and those restarts
    # landed on the 05:00/16:30 KOMETA_TIMES slots, starving every scheduled run.
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^kometa$"; then
        kometa_finished=$(tail -n 20 "$KOMETA_CONFIG/logs/meta.log" 2>/dev/null | grep -c "Finished")
        kometa_validate=$(grep -m1 "Run Command:" "$KOMETA_CONFIG/logs/meta.log" 2>/dev/null | grep -c -- "--validate")
        if [ "$kometa_finished" -eq 0 ] && [ "$kometa_validate" -eq 0 ]; then
            log_mtime=$(stat -c %Y "$KOMETA_CONFIG/logs/meta.log" 2>/dev/null || echo 0)
            now_ts=$(date +%s)
            log_idle_min=$(( (now_ts - log_mtime) / 60 ))
            # Restart only a fresh-but-stalled run. An old log is a missed schedule
            # (warned above); restarting on every check cannot clear it and would keep
            # cancelling the in-container KOMETA_TIMES scheduler.
            if [ "$log_idle_min" -gt 45 ] && [ "$log_idle_min" -lt 720 ]; then
                echo "[$(date +%Y-%m-%d\ %H:%M)] AUTO-HEAL: Kometa run stalled for ${log_idle_min}m without completion, restarting container" >> "$LOG_FILE"
                docker restart kometa >/dev/null 2>&1
                WARNINGS+=("Kometa was hung in an incomplete run (idle ${log_idle_min}m) and was auto-restarted")
            fi
        fi
    fi
else
    WARNINGS+=("Kometa log file not found")
fi

# Floppy (container state + web UI) is covered by the container loop and
# the services.http_probes loop above.

# Check webhook endpoints are reachable
# Simkl (external — verify API host responds, only if internet is online)
if [ "$has_internet" = true ]; then
    simkl_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 --retry 1 --retry-delay 1 -L "https://api.simkl.com" 2>/dev/null)
    if [ -z "$simkl_http" ] || [ "${simkl_http:0:1}" = "5" ] || [ "$simkl_http" = "000" ]; then
        WARNINGS+=("Simkl API unreachable (HTTP $simkl_http)")
    fi
fi

# --- Scheduled task recency ---
# Every cron entry must leave a timestamped log behind; otherwise a silently
# broken cron line stays invisible until someone notices missing reports.
WEEKLY_STALE_MIN=$((THRESH_TASK_STALE_MIN * 8))    # weekly jobs get an 8 day window
MONTHLY_STALE_MIN=$((THRESH_TASK_STALE_MIN * 32))  # monthlies need a full cycle
while IFS='|' read -r task_dir task_max_age task_label; do
    [ -z "$task_dir" ] && continue
    task_log=$(ls -t "$LOG_DIR/$task_dir"/*.log 2>/dev/null | head -1)
    if [ -z "$task_log" ]; then
        WARNINGS+=("$task_label has never logged a run (logs/$task_dir is empty)")
        continue
    fi
    task_age_min=$(( ( $(date +%s) - $(stat -c %Y "$task_log" 2>/dev/null || date +%s) ) / 60 ))
    if [ "$task_age_min" -gt "$task_max_age" ]; then
        WARNINGS+=("$task_label last ran $((task_age_min / 60))h ago (expected within $((task_max_age / 60))h)")
    fi
done <<EOF
backup|$WEEKLY_STALE_MIN|Weekly backup
library-catalog|$WEEKLY_STALE_MIN|Library catalog
metadata-audit|$WEEKLY_STALE_MIN|Metadata audit
episode-gaps|$WEEKLY_STALE_MIN|Episode gaps report
plex-vs-arrs|$WEEKLY_STALE_MIN|Plex vs ARRs comparison
maintenance|$WEEKLY_STALE_MIN|Scheduled maintenance
archive-reports|$THRESH_TASK_STALE_MIN|Archive reports
fix-umtk-overlays|$THRESH_TASK_STALE_MIN|UMTK overlay repair
paperless-backup|$THRESH_TASK_STALE_MIN|Paperless backup
encode-queue|$MONTHLY_STALE_MIN|Encode queue report
storage-report|$MONTHLY_STALE_MIN|Storage report
EOF

# --- Report freshness ---
# A log file only proves that a script started: metadata-audit.sh logged a
# Python traceback on every run for over a week while its log stayed fresh.
# Report-producing tasks must therefore also leave a fresh JSON behind.
while IFS='|' read -r report_name report_max_age report_label; do
    [ -z "$report_name" ] && continue
    report_file="$REPORT_DIR/$report_name"
    if [ ! -f "$report_file" ]; then
        WARNINGS+=("$report_label has never produced reports/$report_name")
        continue
    fi
    report_age_min=$(( ( $(date +%s) - $(stat -c %Y "$report_file" 2>/dev/null || date +%s) ) / 60 ))
    if [ "$report_age_min" -gt "$report_max_age" ]; then
        WARNINGS+=("$report_label is stale (reports/$report_name is $((report_age_min / 1440))d old, expected within $((report_max_age / 1440))d) — last run likely failed")
    fi
done <<EOF
metadata-audit.json|$WEEKLY_STALE_MIN|Metadata audit
library-catalog.json|$WEEKLY_STALE_MIN|Library catalog
episode-gaps.json|$WEEKLY_STALE_MIN|Episode gaps
plex-vs-arrs.json|$WEEKLY_STALE_MIN|Plex vs ARRs comparison
encode-queue.json|$MONTHLY_STALE_MIN|Encode queue
storage-report.json|$MONTHLY_STALE_MIN|Storage usage
EOF

# --- PiBoard data collector heartbeat (cron every minute) ---
PIBOARD_DATA_FILE="$HOME/docker/piboard/data/system-status.json"
piboard_data_age_min=-1
if [ -f "$PIBOARD_DATA_FILE" ]; then
    piboard_data_age_min=$(( ( $(date +%s) - $(stat -c %Y "$PIBOARD_DATA_FILE" 2>/dev/null || echo 0) ) / 60 ))
fi
if [ "$piboard_data_age_min" -lt 0 ]; then
    WARNINGS+=("PiBoard has never produced system-status.json (data collector broken)")
elif [ "$piboard_data_age_min" -gt "$THRESH_PIBOARD_DATA_STALE_MIN" ]; then
    # One auto-heal attempt: collector is idempotent and flock-guarded
    timeout 120 bash "$SCRIPTS_DIR/piboard-data.sh" >/dev/null 2>&1
    piboard_data_age_min=$(( ( $(date +%s) - $(stat -c %Y "$PIBOARD_DATA_FILE" 2>/dev/null || echo 0) ) / 60 ))
    if [ "$piboard_data_age_min" -gt "$THRESH_PIBOARD_DATA_STALE_MIN" ]; then
        WARNINGS+=("PiBoard data collector stalled (dashboard data ${piboard_data_age_min}min old)")
    else
        WARNINGS+=("PiBoard data collector had stalled and was refreshed on demand")
    fi
fi

# --- Backup freshness & integrity ---
# The weekly archives are the only copy of the configs and databases, so the
# contents are verified (not just the ZIP structure) once per new archive.
latest_backup=$(ls -t "$BACKUP_DIR/${SERVER_HOSTNAME}-backup-"*.zip 2>/dev/null | head -1)
if [ -z "$latest_backup" ]; then
    ISSUES+=("No config backup archive found in $BACKUP_DIR")
else
    backup_age_days=$(( ( $(date +%s) - $(stat -c %Y "$latest_backup" 2>/dev/null || echo 0) ) / 86400 ))
    if [ "$backup_age_days" -gt "$THRESH_BACKUP_MAX_AGE_DAYS" ]; then
        ISSUES+=("Last backup is ${backup_age_days} days old ($(basename "$latest_backup"))")
    fi

    backup_stamp_file="$LOG_DIR/healthcheck/.backup_verified"
    backup_stamp="$(stat -c '%n:%Y' "$latest_backup" 2>/dev/null)"
    if [ "$(cat "$backup_stamp_file" 2>/dev/null)" != "$backup_stamp" ]; then
        backup_problem=""
        if ! unzip -tq "$latest_backup" >/dev/null 2>&1; then
            backup_problem="archive is corrupt"
        else
            backup_entries=$(unzip -Z1 "$latest_backup" 2>/dev/null)
            backup_missing=()
            for required_artifact in \
                "kometa/config/config.yml" \
                "kometa/scripts/config.yml" \
                "crontab.txt" \
                "docker/edge/Caddyfile" \
                "docker/aura/config/AURA.db"
            do
                grep -qx "$required_artifact" <<< "$backup_entries" || backup_missing+=("$required_artifact")
            done
            grep -qE '^docker/floppy/(floppy\.dump|db\.sqlite3)$' <<< "$backup_entries" \
                || backup_missing+=("docker/floppy database")
            [ ${#backup_missing[@]} -gt 0 ] && backup_problem="is missing ${backup_missing[*]}"
        fi
        if [ -n "$backup_problem" ]; then
            ISSUES+=("Backup $backup_problem ($(basename "$latest_backup"))")
        else
            echo "$backup_stamp" > "$backup_stamp_file"
        fi
    fi

    # Floppy writes its own daily PostgreSQL dump; it must never go stale
    latest_floppy_dump=$(ls -t "$HOME/docker/floppy/backups/postgres/"*.dump 2>/dev/null | head -1)
    if [ -z "$latest_floppy_dump" ]; then
        WARNINGS+=("Floppy has no PostgreSQL dump in docker/floppy/backups/postgres")
    else
        floppy_dump_age_h=$(( ( $(date +%s) - $(stat -c %Y "$latest_floppy_dump" 2>/dev/null || echo 0) ) / 3600 ))
        if [ "$floppy_dump_age_h" -gt 36 ]; then
            WARNINGS+=("Floppy internal PostgreSQL dump is ${floppy_dump_age_h}h old")
        fi
    fi
fi

# Paperless-ngx writes its own nightly pg_dump + exporter mirror to the HDD;
# it is independent of the weekly config archive and must never go stale.
latest_paperless_dump=$(ls -t /mnt/Media/backups/paperless-ngx/db-*.sql.gz 2>/dev/null | head -1)
if [ -z "$latest_paperless_dump" ]; then
    WARNINGS+=("Paperless has no DB dump in /mnt/Media/backups/paperless-ngx")
else
    paperless_dump_age_h=$(( ( $(date +%s) - $(stat -c %Y "$latest_paperless_dump" 2>/dev/null || date +%s) ) / 3600 ))
    if [ "$paperless_dump_age_h" -gt 36 ]; then
        WARNINGS+=("Paperless DB dump is ${paperless_dump_age_h}h old")
    fi
fi

# Check AURA (MediUX artwork sync) — a stopped container is already reported by
# the container loop above, so this block only inspects a running one.
if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx aura; then
    aura_http=$(curl -s -o /dev/null -w "%{http_code}" --max-time 5 -L "http://localhost:3000/" 2>/dev/null)
    # AURA v1.0 (single-port Go build) exposes a JSON health probe; it replaces the
    # old "adding full routes" log marker, which v1.0 no longer emits.
    aura_health=$(curl -s --max-time 5 "http://localhost:3000/api/health" 2>/dev/null)
    if [ "$aura_http" != "200" ]; then
        ISSUES+=("AURA web UI unreachable at http://localhost:3000 (HTTP $aura_http)")
    elif ! printf '%s' "$aura_health" | grep -q '"database":"ok"'; then
        ISSUES+=("AURA /api/health does not report database ok (degraded startup, config/routes not loaded)")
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

# Re-alert bookkeeping: a fingerprint that never changes used to be sent exactly
# once, so a standing problem could be forgotten after a single notification.
RENAG_SINCE_FILE="$LOG_DIR/healthcheck/.fingerprint_since"
RENAG_SENT_FILE="$LOG_DIR/healthcheck/.fingerprint_last_sent"
RENAG_SEC=$((THRESH_RENAG_HOURS * 3600))
now_ts=$(date +%s)

should_alert() {
    # Echoes a suffix for the alert title when re-alerting, nothing otherwise.
    # Returns 0 (alert now) or 1 (already reported, stay quiet).
    if [ "$CURRENT_FINGERPRINT" != "$PREV_FINGERPRINT" ]; then
        echo "$now_ts" > "$RENAG_SINCE_FILE"
        echo "$now_ts" > "$RENAG_SENT_FILE"
        return 0
    fi
    local since_ts last_sent
    since_ts=$(cat "$RENAG_SINCE_FILE" 2>/dev/null || echo "$now_ts")
    last_sent=$(cat "$RENAG_SENT_FILE" 2>/dev/null || echo "$since_ts")
    if [ $((now_ts - since_ts)) -ge "$RENAG_SEC" ] && [ $((now_ts - last_sent)) -ge "$RENAG_SEC" ]; then
        echo "$now_ts" > "$RENAG_SENT_FILE"
        echo " (still open $(( (now_ts - since_ts) / 3600 ))h)"
        return 0
    fi
    return 1
}

if [ ${#ISSUES[@]} -gt 0 ]; then
    # Alert on new issues, and re-alert an unchanged set every THRESH_RENAG_HOURS
    renag_suffix=$(should_alert)
    if [ $? -eq 0 ]; then
        desc=""
        for issue in "${ISSUES[@]}"; do
            desc+="• $issue"$'\n'
        done
        for warn in "${WARNINGS[@]}"; do
            desc+="• ⚠ $warn"$'\n'
        done
        # Build a short summary for the title (e.g. "sonarr, disk, backup")
        title_summary=$(printf '%s\n' "${ISSUES[@]}" "${WARNINGS[@]}" | sed -E \
            -e 's/^Service ([^ ]+) .*/\1/' \
            -e 's/^Container ([^ ]+) .*/\1/' \
            -e 's/^([^ ]+) not responding.*/\1/' \
            -e 's/.*[Bb]ackup.*/backup/' \
            -e 's/.*(SMART|reallocated|pending sector).*/disk health/' \
            -e 's/^Media drive.*/disk/' \
            -e 's/.*[Dd]isk.*/disk/' \
            -e 's/.*[Mm]emory.*/memory/' \
            -e 's/.*temperature.*/temp/' \
            -e 's/.*(has not run|has never logged|last ran).*/stale task/' \
            -e 's/.*PiBoard.*/piboard/' \
            -e 's/.*smart filter.*/smart filters/' \
            | cut -c1-60 | sort -u | paste -sd', ')
        discord_notify "error" "❌ Health Check — $title_summary$renag_suffix" "$desc"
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
    renag_suffix=$(should_alert)
    if [ $? -eq 0 ]; then
        desc=""
        for warn in "${WARNINGS[@]}"; do
            desc+="• $warn"$'\n'
        done
        discord_notify "warning" "⚠️ Health Check — warnings$renag_suffix" "$desc"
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
    rm -f "$LAST_ALERT_FILE" "$RENAG_SINCE_FILE" "$RENAG_SENT_FILE"
fi

# Healthy — single heartbeat line
echo "[$(date +%Y-%m-%d\ %H:%M)] OK" >> "$LOG_FILE"
exit 0
