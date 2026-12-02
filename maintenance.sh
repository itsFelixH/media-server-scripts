#!/bin/bash
# Media Server Maintenance Script

####### HELP #######
if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    cat <<'HELP'
Media Server Maintenance — Interactive maintenance menu for the Plex stack.

Usage: maintenance.sh [-h|--help] [--scheduled] [--update-plex] [--truncate-logs] [--clean-docker] [--no-discord]

Options:
  -h, --help        Show this help message
  --scheduled       Run unattended scheduled maintenance (system updates incl. Plex
                    Media Server, Docker updates, config validation, token check,
                    disk cleanup)
  --update-plex     Only refresh the package lists and upgrade Plex Media Server
  --truncate-logs   Truncate Docker container JSON logs (>1MB) without interactive prompts
                    (containers with native max-size rotation are skipped)
  --clean-docker    Prune Docker dangling images, unused volumes, and truncate logs
  --no-discord      Skip Discord notifications

Interactive menu includes: system updates (incl. Plex), Docker management, service
restarts, disk maintenance, health checks, network diagnostics, config validation.
HELP
    exit 0
fi

NO_DISCORD=false
for arg in "$@"; do
    [[ "$arg" == "--no-discord" ]] && NO_DISCORD=true
done

####### CONFIGURATION #######
SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTS_DIR/config.sh"

LOG_FILE="${LOG_DIR}/maintenance/maintenance_$(date +%Y%m%d_%H%M%S).log"
mkdir -p "$LOG_DIR/maintenance"

# Redirect all output to log file and terminal
exec > >(tee -a "$LOG_FILE") 2>&1

# Alias for Kometa config path (used by validate_configs and disk_maintenance)
BASE_PATH="$KOMETA_CONFIG"


######## DEPENDENCY CHECK ########

MISSING_DEPS=()

# Required - auto-install
if ! command -v jq &>/dev/null; then
    echo "Installing jq..."
    sudo apt-get install -y jq >/dev/null 2>&1
fi

if ! command -v bc &>/dev/null; then
    echo "Installing bc..."
    sudo apt-get install -y bc >/dev/null 2>&1
fi

# Optional - warn if missing
command -v curl &>/dev/null || MISSING_DEPS+=("curl (notifications, network checks)")
command -v nslookup &>/dev/null || MISSING_DEPS+=("nslookup (DNS check) - install dnsutils")
command -v python3 &>/dev/null || MISSING_DEPS+=("python3 (config validation)")
if command -v python3 &>/dev/null && ! python3 -c "import yaml" 2>/dev/null; then
    MISSING_DEPS+=("python3-yaml (config validation) - install python3-yaml")
fi
command -v lsb_release &>/dev/null || MISSING_DEPS+=("lsb_release (system info) - install lsb-release")

if [ ${#MISSING_DEPS[@]} -gt 0 ]; then
    echo "WARNING: Optional dependencies missing (some features may not work):"
    for dep in "${MISSING_DEPS[@]}"; do
        echo "  - $dep"
    done
    echo
fi

######## FUNCTIONS ########

# Initialize logging
init_logging() {
    echo "===== Maintenance Started: $(date) ====="
    echo "System: $(lsb_release -d | cut -f2-)"
    echo "Kernel: $(uname -r)"
    echo "======================================="
}

SCRIPT_NAME="maintenance.sh"

# Plex ships its Debian package and its systemd unit under the same name. The unit is
# configurable (services.plex) because of the drop-in override, the package is not.
PLEX_PACKAGE="plexmediaserver"

# Local notification wrapper
notify() {
    local message="$1" status="$2"
    discord_notify "$status" "$( [ "$status" = "error" ] && echo "❌" || echo "✅") $message"
}

# Plex Media Server update (explicit, because apt's generic upgrade cannot be trusted with it)
#
# The Plex .deb comes from repo.plex.tv and carries its own origin, so unattended-upgrades
# never touches it (Allowed-Origins only lists Ubuntu security). And whenever a release
# bumps a library dependency, `apt-get upgrade` answers "kept back" and silently leaves the
# server at its install version - which is how jarvis stayed on 1.41.4 while Plex advertised
# 1.43.6 for months. `install --only-upgrade` resolves those dependencies and gives us the
# exact from -> to versions to log and notify.
update_plex() {
    echo "---- PLEX MEDIA SERVER UPDATE ----"

    if ! grep -qE '^deb[[:space:]].*plex\.tv' /etc/apt/sources.list.d/*.list 2>/dev/null; then
        echo "[✗] Plex repository missing from /etc/apt/sources.list.d - cannot update"
        echo "    Expected: deb [signed-by=/usr/share/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main"
        notify "Plex update skipped: repo.plex.tv is missing from the apt sources" "error"
        return 1
    fi

    local installed candidate
    installed=$(dpkg-query -W -f='${Version}' "$PLEX_PACKAGE" 2>/dev/null)
    candidate=$(apt-cache policy "$PLEX_PACKAGE" 2>/dev/null | awk '/Candidate:/ {print $2; exit}')

    if [ -z "$installed" ] || [ -z "$candidate" ] || [ "$candidate" == "(none)" ]; then
        echo "[✗] Could not resolve Plex versions (installed='${installed}' candidate='${candidate}')"
        notify "Plex update check failed: no candidate version from repo.plex.tv" "error"
        return 1
    fi

    if [ "$installed" == "$candidate" ]; then
        echo "[✓] Plex Media Server already current ($installed)"
        return 0
    fi

    echo "[↑] Upgrading Plex Media Server: $installed -> $candidate"

    # The .deb post-install script restarts the unit itself; remember whether it was
    # running at all so a deliberately stopped server is not started behind our back.
    local was_active=false
    systemctl is-active --quiet "$PLEX_SERVICE" && was_active=true

    if ! sudo DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y "$PLEX_PACKAGE"; then
        echo "[✗] Plex upgrade $installed -> $candidate failed"
        notify "Plex upgrade FAILED: $installed -> $candidate" "error"
        return 1
    fi

    local updated
    updated=$(dpkg-query -W -f='${Version}' "$PLEX_PACKAGE" 2>/dev/null)
    if [ "$updated" != "$candidate" ]; then
        echo "[✗] Plex reports $updated after the upgrade, expected $candidate"
        notify "Plex upgrade incomplete: running $updated, expected $candidate" "error"
        return 1
    fi

    # A failed schema migration can leave the unit "active" while it refuses connections,
    # so wait for the HTTP endpoint (max 5 min - a schema bump on a large library is slow)
    # instead of trusting systemctl.
    local waited=0
    while [ "$waited" -lt 300 ]; do
        if curl -fsS --max-time 5 -o /dev/null "$PLEX_URL/identity"; then
            echo "[✓] Plex updated to $updated and answering on $PLEX_URL"
            notify "Plex updated: $installed -> $updated" "success"
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done

    if $was_active; then
        echo "[✗] Plex upgraded to $updated but the API did not answer within 300s"
        notify "Plex upgraded to $updated but the API is not responding - check the service" "error"
        return 1
    fi

    echo "[✓] Plex updated to $updated (service was inactive before the upgrade)"
    return 0
}

# System maintenance
system_maintenance() {
    echo "---- SYSTEM MAINTENANCE ----"
    local success=true
    
    # Update package lists
    if ! sudo apt-get update -y; then
        echo "ERROR: Failed to update package lists"
        notify "System maintenance failed at package update" "error"
        success=false
    fi
    
    # Upgrade packages
    if $success && ! sudo apt-get upgrade -y; then
        echo "ERROR: Failed to upgrade packages"
        notify "System maintenance failed at package upgrade" "error"
        success=false
    fi
    
    # Plex is upgraded explicitly rather than left to the generic upgrade above - see
    # update_plex() for why a "kept back" package would otherwise freeze the server.
    # A failure must not end in the "completed successfully" notification below: the
    # version mismatch / dead API may be a broken schema migration that needs a human.
    if $success; then
        update_plex || success=false
    fi

    # Cleanup
    if $success; then
        sudo apt-get autoremove -y
        sudo apt-get autoclean -y
        sudo journalctl --vacuum-time=3d
        echo "System maintenance completed"
        notify "System maintenance completed successfully" "success"
    fi
}

# Update media tools
update_media_tools() {
    echo "---- MEDIA TOOLS UPDATE ----"
    echo "[✓] No pip-based media tools to update (Floppy runs as Docker container)"
}

# Update Docker containers
# Check for available Docker image updates (without pulling)
check_docker_updates() {
    echo "---- DOCKER IMAGE UPDATE CHECK ----"
    local updates_available=0

    for container in "${DOCKER_CONTAINERS[@]}"; do
        # Image the container actually runs. Reading it out of the compose file broke
        # on multi-service stacks (floppy, homeassistant): the grep matched every
        # "image:" line and produced a multi-line, unusable reference.
        local image
        image=$(docker inspect --format='{{.Config.Image}}' "$container" 2>/dev/null)
        [ -z "$image" ] && continue


        # A container is behind when a newer image was pulled but never applied, or
        # when the registry tag moved past the local digest. container_update_available()
        # owns that rule; the digest fetched here is passed along so each container
        # costs exactly one registry request. (It must not use `docker manifest
        # inspect`: multi-arch tags only expose their per-platform manifests there,
        # which reported every such image as outdated.)
        local remote_digest
        remote_digest=$(remote_image_digest "$image")

        if [ -z "$remote_digest" ]; then
            echo "  [?] $container ($image) — could not check"
        elif [ "$(container_update_available "$container" "$image" "$remote_digest")" = true ]; then
            echo "  [↑] $container ($image) — update available"
            ((updates_available++))
        else
            echo "  [✓] $container ($image) — up to date"
        fi
    done

    echo
    if [ "$updates_available" -gt 0 ]; then
        echo "$updates_available update(s) available. Run 'Update Docker Containers' to apply."
    else
        echo "All containers are up to date."
    fi
}

update_containers() {
    echo "---- DOCKER CONTAINER UPDATES ----"
    local updated=0
    local failed=0

    for container in "${DOCKER_CONTAINERS[@]}"; do
        # Project dir and service name come from the container's compose labels, so
        # multi-container stacks (NetBird: netbird-dashboard runs as service
        # "dashboard") and stacks outside ~/docker/<container> need no mapping.
        local compose_dir compose_service
        compose_dir=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$container" 2>/dev/null)
        compose_service=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$container" 2>/dev/null)
        [ -n "$compose_dir" ] || compose_dir="$HOME/docker/$container"
        [ -n "$compose_service" ] || compose_service="$container"
        if [ -f "$compose_dir/docker-compose.yml" ]; then
            echo "Updating $container..."
            local image
            image=$(docker inspect --format='{{.Config.Image}}' "$container" 2>/dev/null)
            if cd "$compose_dir" && docker compose pull "$compose_service" 2>&1 | grep -q "Downloaded newer image\|Pull complete"; then
                docker compose up -d "$compose_service"
                # `up -d` does not reliably recreate a container whose image was just
                # pulled (piboard kept running its old nginx image), so verify the
                # container is on the tag's image and force it when it is not.
                if [ "$(container_update_available "$container" "$image")" = true ]; then
                    docker compose up -d --force-recreate --no-deps "$compose_service" >/dev/null 2>&1
                fi
                echo "[✓] $container updated and restarted"
                ((updated++))
            else
                docker compose up -d "$compose_service" >/dev/null 2>&1
                echo "[=] $container already up to date"
            fi
        else
            echo "[✗] $container compose file not found at $compose_dir"
            ((failed++))
        fi
    done

    echo
    echo "Summary: $updated updated, $failed failed, $((${#DOCKER_CONTAINERS[@]} - updated - failed)) already current"
    if [ "$updated" -gt 0 ]; then
        notify "Updated $updated Docker container(s)" "success"
    fi
    if [ "$failed" -gt 0 ]; then
        notify "Failed to update $failed container(s)" "error"
    fi
}

# Truncate Docker container JSON logs to prevent disk exhaustion.
# Containers with native log rotation (max-size) are skipped: Docker already caps those
# logs, and truncating a file the daemon is actively appending to can leave NUL padding
# that makes `docker logs --tail` hang (incident 2026-11-24, dockerd at 370% CPU).
truncate_container_logs() {
    echo "---- DOCKER CONTAINER LOG TRUNCATION ----"
    local total_truncated=0
    local total_bytes=0
    local native_skipped=0

    # Truncate JSON log files directly via Docker LogPath
    for container in $(docker ps -qa 2>/dev/null); do
        local name
        name=$(docker inspect --format="{{.Name}}" "$container" 2>/dev/null | sed "s/^\///")
        local logpath
        logpath=$(docker inspect --format="{{.LogPath}}" "$container" 2>/dev/null)

        # Skip containers that rotate their own logs (native max-size in compose/daemon.json)
        local max_size
        max_size=$(docker inspect --format="{{index .HostConfig.LogConfig.Config \"max-size\"}}" "$container" 2>/dev/null)
        if [ -n "$max_size" ]; then
            native_skipped=$((native_skipped + 1))
            continue
        fi

        if [ -n "$logpath" ] && [ -f "$logpath" ]; then
            local size
            size=$(sudo stat -c%s "$logpath" 2>/dev/null || echo 0)
            if [ "$size" -gt 1048576 ]; then # > 1 MB
                local size_mb=$(( size / 1048576 ))
                echo "  Truncating log for $name (${size_mb} MB)..."
                sudo truncate -s 0 "$logpath" 2>/dev/null || true
                ((total_truncated++))
                total_bytes=$(( total_bytes + size ))
            fi
        fi
    done

    # Sweep orphaned/stopped container logs in /var/lib/docker/containers.
    # Only live *-json.log files are touched (never rotated/archived ones), and never
    # files belonging to containers that rotate natively.
    if sudo test -d /var/lib/docker/containers 2>/dev/null; then
        while IFS= read -r logfile; do
            [ -z "$logfile" ] && continue
            case "$logfile" in
                *-json.log) ;;
                *) continue ;;
            esac
            local cid
            cid=$(basename "$(dirname "$logfile")")
            local orphan_max
            orphan_max=$(docker inspect --format="{{index .HostConfig.LogConfig.Config \"max-size\"}}" "$cid" 2>/dev/null)
            if [ -n "$orphan_max" ]; then
                continue
            fi
            local sz
            sz=$(sudo stat -c%s "$logfile" 2>/dev/null || echo 0)
            if [ "$sz" -gt 5242880 ]; then # > 5 MB
                sudo truncate -s 0 "$logfile" 2>/dev/null || true
                ((total_truncated++))
                total_bytes=$(( total_bytes + sz ))
            fi
        done < <(sudo find /var/lib/docker/containers/ -name "*-json.log" -type f 2>/dev/null)
    fi

    if [ "$native_skipped" -gt 0 ]; then
        echo "[i] Skipped $native_skipped container(s) with native log rotation (max-size)"
    fi

    if [ "$total_truncated" -gt 0 ]; then
        local saved_mb=$(( total_bytes / 1048576 ))
        echo "[✓] Truncated $total_truncated container log file(s), reclaimed ~${saved_mb} MB"
        notify "Truncated $total_truncated container log(s), reclaimed ~${saved_mb} MB" "success"
    else
        echo "[✓] All Docker container logs within normal limits"
    fi
}

# Clean Docker cache (dangling images, build cache, unused networks, oversized logs)
clean_docker() {
    echo "---- DOCKER CLEANUP ----"
    local before=$(docker system df --format '{{.Reclaimable}}' 2>/dev/null | head -1)
    docker system prune -f --volumes 2>/dev/null
    docker image prune -f 2>/dev/null
    truncate_container_logs
    local after=$(docker system df --format '{{.Reclaimable}}' 2>/dev/null | head -1)
    echo "[✓] Docker cleanup complete (was: $before reclaimable)"
}

# Service management
manage_services() {
    echo "---- SERVICE MANAGEMENT ----"
    
    # Restart Plex Media Server
    sudo systemctl restart "$PLEX_SERVICE"
    echo "Plex Media Server restarted"
    
    # Restart *Arr services
    for service in "${ARR_SERVICES[@]}"; do
        if systemctl is-enabled --quiet "$service" 2>/dev/null; then
            sudo systemctl restart "$service"
            echo "$service restarted"
        fi
    done
    
    # Verify service status
    echo -e "\nService Status:"
    for service in "$PLEX_SERVICE" "${ARR_SERVICES[@]}"; do
        if systemctl is-active --quiet "$service"; then
            echo "[✓] $service is running"
        else
            echo "[✗] $service is NOT running"
            notify "Service $service is not running" "error"
        fi
    done
    
    # Restart Docker containers
    echo -e "\nDocker Containers:"
    for container in "${DOCKER_CONTAINERS[@]}"; do
        if [ -n "$(docker ps -q -f "name=^${container}$" 2>/dev/null)" ]; then
            docker restart "$container" >/dev/null 2>&1
            echo "[✓] $container restarted"
        else
            echo "[✗] $container not running"
            notify "Docker container $container not running" "error"
        fi
    done
}

# Disk space management
disk_maintenance() {
    echo "---- DISK MAINTENANCE ----"
    
    # Cleanup old script logs across all subdirectories (older than retention period)
    local deleted=$(find "$LOG_DIR" -type f -name "*.log" -mtime +$RETENTION_LOGS_DAYS -delete -print 2>/dev/null | wc -l)
    echo "[✓] Cleaned $deleted old script log file(s)"

    # Cleanup old Kometa logs
    find "$BASE_PATH/logs" -type f -name "*.log" -mtime +$RETENTION_LOGS_DAYS -delete 2>/dev/null
    echo "[✓] Cleaned old Kometa log files"

    # Cleanup old UMTK logs
    local umtk_deleted=$(find "$UMTK_LOGS_DIR" -type f -name "UMTK_*.log" -mtime +$RETENTION_UMTK_LOGS_DAYS -delete -print 2>/dev/null | wc -l)
    echo "[✓] Cleaned $umtk_deleted old UMTK log file(s)"
    
    # Show disk usage
    echo -e "\nDisk Usage:"
    df -h / | awk 'NR>1 {print "  Root FS: " $5 " used (" $3 "/" $2 ")"}'
    df -h /mnt/Media 2>/dev/null | awk 'NR>1 {print "  Media:   " $5 " used (" $3 "/" $2 ")"}'
    echo -e "\n  Largest directories in config:"
    du -sh "$BASE_PATH"/* 2>/dev/null | sort -hr | head -n 5 | sed 's/^/  /'
}

# Health check
health_check() {
    echo "---- SYSTEM HEALTH CHECK ----"
    local issues=0
    
    # Check service status
    echo "Services:"
    for service in "$PLEX_SERVICE" "${ARR_SERVICES[@]}"; do
        if systemctl is-active "$service" >/dev/null 2>&1; then
            echo "  [✓] $service is running"
        else
            echo "  [✗] $service is DOWN"
            notify "Service $service is down" "error"
            ((issues++))
        fi
    done
    
    # Check Docker containers
    echo -e "\nDocker Containers:"
    for container in "${DOCKER_CONTAINERS[@]}"; do
        if docker ps --format '{{.Names}}' | grep -q "^${container}$"; then
            echo "  [✓] $container is running"
        else
            echo "  [✗] $container is DOWN"
            notify "Docker container $container is down" "error"
            ((issues++))
        fi
    done
    
    # Check disk space
    echo -e "\nDisk Space:"
    local disk_usage=$(df -h / | awk 'NR==2 {print $5}' | tr -d '%')
    if [ "$disk_usage" -gt "$THRESH_DISK_ROOT_CRITICAL" ]; then
        echo "  [✗] WARNING: Root disk usage at ${disk_usage}%"
        notify "High disk usage: ${disk_usage}%" "error"
        ((issues++))
    elif [ "$disk_usage" -gt "$THRESH_DISK_ROOT_WARN" ]; then
        echo "  [!] CAUTION: Root disk usage at ${disk_usage}%"
    else
        echo "  [✓] Root disk usage: ${disk_usage}%"
    fi
    
    # Check memory usage
    echo -e "\nMemory:"
    local mem_info=$(free | awk '/Mem:/ {printf "%.0f", ($3/$2)*100}')
    if [ "$mem_info" -gt "$THRESH_DISK_ROOT_CRITICAL" ]; then
        echo "  [✗] WARNING: Memory usage at ${mem_info}%"
        notify "High memory usage: ${mem_info}%" "error"
        ((issues++))
    elif [ "$mem_info" -gt "$THRESH_DISK_ROOT_WARN" ]; then
        echo "  [!] CAUTION: Memory usage at ${mem_info}%"
    else
        echo "  [✓] Memory usage: ${mem_info}%"
    fi
    free -h | awk '/Mem:/{print "  Total: " $2 ", Used: " $3 ", Available: " $7}'
    
    # Check system load
    echo -e "\nSystem Load:"
    local load_1min=$(uptime | awk -F'load average:' '{print $2}' | awk '{print $1}' | tr -d ',')
    local cores=$(nproc)
    if (( $(echo "$load_1min > $cores" | bc -l 2>/dev/null || echo 0) )); then
        echo "  [✗] WARNING: High load average: $load_1min (cores: $cores)"
        notify "High system load: $load_1min" "error"
        ((issues++))
    else
        echo "  [✓] Load average: $load_1min (cores: $cores)"
    fi
    
    # Check internet connectivity
    echo -e "\nConnectivity:"
    if ping -c1 -W5 8.8.8.8 >/dev/null 2>&1; then
        echo "  [✓] Internet connectivity OK"
    else
        echo "  [✗] WARNING: No internet connectivity"
        notify "Internet connectivity lost" "error"
        ((issues++))
    fi
    
    # Check uptime
    echo -e "\nSystem Info:"
    echo "  Uptime: $(uptime -p)"
    echo "  Load: $(uptime | awk -F'load average:' '{print $2}')"
    
    # Summary
    echo -e "\n---- HEALTH SUMMARY ----"
    if [ "$issues" -eq 0 ]; then
        echo "[✓] All systems healthy"
        notify "Health check passed - all systems OK" "success"
    else
        echo "[✗] Found $issues issue(s) - check logs above"
        notify "Health check found $issues issues" "error"
    fi
}

# Temperature monitoring
check_temperature() {
    echo "---- TEMPERATURE CHECK ----"
    for thermal in /sys/class/thermal/thermal_zone*/temp; do
        if [ -r "$thermal" ]; then
            temp=$(cat "$thermal")
            zone=$(basename $(dirname "$thermal"))
            temp_c=$((temp / 1000))
            if [ "$temp_c" -gt "$THRESH_TEMP_CRITICAL" ]; then
                echo "[✗] $zone: ${temp_c}°C - HIGH TEMPERATURE"
                notify "High temperature: $zone ${temp_c}°C" "error"
            elif [ "$temp_c" -gt "$THRESH_TEMP_WARN" ]; then
                echo "[!] $zone: ${temp_c}°C - WARM"
            else
                echo "[✓] $zone: ${temp_c}°C"
            fi
        fi
    done
}

# Network connectivity
check_network() {
    echo "---- NETWORK CONNECTIVITY ----"
    # Test specific services
    curl -s --max-time 5 https://api.themoviedb.org >/dev/null && echo "[✓] TMDB API reachable" || echo "[✗] TMDB API unreachable"
    curl -s --max-time 5 -L https://api.simkl.com >/dev/null && echo "[✓] Simkl API reachable" || echo "[✗] Simkl API unreachable"
    curl -s -o /dev/null --max-time 5 -L http://localhost:8000/ && echo "[✓] Floppy reachable" || echo "[✗] Floppy unreachable"
    nslookup example.com >/dev/null 2>&1 && echo "[✓] DNS resolution OK" || echo "[✗] DNS resolution failed"
}

# Process monitoring
check_processes() {
    echo "---- PROCESS MONITORING ----"
    # Check for zombie processes
    zombies=$(ps aux | awk '$8 ~ /^Z/ { count++ } END { print count+0 }')
    [ "$zombies" -gt 0 ] && echo "[✗] WARNING: $zombies zombie processes" || echo "[✓] No zombie processes"
    
    # Show top CPU processes
    echo "Top CPU processes:"
    ps aux --sort=-%cpu | head -4 | tail -3
}

# Configuration validation
validate_configs() {
    echo "---- CONFIGURATION VALIDATION ----"
    
    local valid=0 invalid=0 missing=0

    # Helper: validate a single YAML file
    validate_yaml() {
        local file="$1"
        local label="$2"
        if [ ! -f "$file" ]; then
            echo "[✗] $label — not found"
            ((missing++))
            return 1
        fi
        local err
        err=$(python3 -c "
import yaml, sys
try:
    with open('$file', 'r') as f:
        yaml.safe_load(f)
except yaml.YAMLError as e:
    mark = getattr(e, 'problem_mark', None)
    if mark:
        print(f'Line {mark.line + 1}, col {mark.column + 1}: {e.problem}')
    else:
        print(str(e)[:120])
    sys.exit(1)
" 2>&1)
        if [ $? -eq 0 ]; then
            echo "[✓] $label"
            ((valid++))
        else
            echo "[✗] $label — $err"
            ((invalid++))
            return 1
        fi
    }

    echo ""
    echo "Kometa core configs:"
    validate_yaml "$BASE_PATH/config.yml" "config.yml"
    validate_yaml "$BASE_PATH/movies.yml" "movies.yml"
    validate_yaml "$BASE_PATH/tv.yml" "tv.yml"
    [ -f "$BASE_PATH/playlists.yml" ] && validate_yaml "$BASE_PATH/playlists.yml" "playlists.yml"

    echo ""
    echo "Kometa metadata files:"
    if [ -d "$METADATA_DIR" ]; then
        while IFS= read -r yml_file; do
            local rel_path="${yml_file#$BASE_PATH/}"
            validate_yaml "$yml_file" "$rel_path"
        done < <(find "$METADATA_DIR" -name "*.yml" -type f | sort)
    else
        echo "[!] Metadata directory not found: $METADATA_DIR"
    fi

    echo ""
    echo "Kometa overlay files:"
    if [ -d "$BASE_PATH/overlays" ]; then
        while IFS= read -r yml_file; do
            local rel_path="${yml_file#$BASE_PATH/}"
            validate_yaml "$yml_file" "$rel_path"
        done < <(find "$BASE_PATH/overlays" -name "*.yml" -type f | sort)
    fi

    echo ""
    echo "External configs:"
    validate_yaml "$UMTK_CONFIG_DIR/config.yml" "UMTK config.yml"
    validate_yaml "$UMTK_CONFIG_DIR/tssk_config.yml" "UMTK tssk_config.yml"
    validate_yaml "$SCRIPTS_DIR/config.yml" "Scripts config.yml"
    
    # ImageMaid .env (not YAML, just check existence)
    local imagemaid_env="$IMAGEMAID_CONFIG_DIR/.env"
    if [ -f "$imagemaid_env" ]; then
        echo "[✓] ImageMaid .env exists"
        ((valid++))
    else
        echo "[✗] ImageMaid .env not found"
        ((missing++))
    fi
    
    # Check log directory
    [ -d "$LOG_DIR" ] && echo "[✓] Log directory exists" || echo "[✗] Log directory missing"

    echo ""
    echo "Results: $valid valid, $invalid invalid, $missing missing"
    
    if [ $invalid -gt 0 ]; then
        notify "YAML validation failed: $invalid file(s) have syntax errors" "error"
    fi
}

# Token consistency check
check_token_consistency() {
    echo "---- TOKEN CONSISTENCY CHECK ----"
    
    # Extract Plex tokens from all configs
    local kometa_token=$(grep -oP '(?<=token: ).*' "$BASE_PATH/config.yml" 2>/dev/null | head -1 | tr -d ' ')
    local umtk_token=$(grep -oP "(?<=plex_token.: ').*(?=')" "$UMTK_CONFIG_DIR/config.yml" 2>/dev/null)
    local imagemaid_token=$(grep -oP '(?<=PLEX_TOKEN=).*' "$IMAGEMAID_CONFIG_DIR/.env" 2>/dev/null)
    
    if [ -z "$kometa_token" ]; then
        echo "[✗] Could not read Plex token from Kometa config"
        return
    fi
    
    local mismatch=false
    
    if [ -n "$umtk_token" ] && [ "$umtk_token" != "$kometa_token" ]; then
        echo "[✗] UMTK token does not match Kometa token"
        notify "Plex token mismatch: UMTK token differs from Kometa" "error"
        mismatch=true
    fi
    
    if [ -n "$imagemaid_token" ] && [ "$imagemaid_token" != "$kometa_token" ]; then
        echo "[✗] ImageMaid token does not match Kometa token"
        notify "Plex token mismatch: ImageMaid token differs from Kometa" "error"
        mismatch=true
    fi
    
    if [ "$mismatch" == false ]; then
        echo "[✓] Plex token consistent across all configs"
    fi
}



######## MENU ########
show_main_menu() {
    clear
    echo "==================================="
    echo "  Media Server Maintenance Script  "
    echo "==================================="
    echo
    echo "---------------------------------"
    echo " 1: System Maintenance"
    echo " 2: Update Media Tools"
    echo " 3: Update Docker Containers"
    echo " 4: Restart Services"
    echo " 5: Disk Maintenance"
    echo " 6: Health Check"
    echo " 7: Temperature Check"
    echo " 8: Network Check"
    echo " 9: Process Monitor"
    echo "10: Config Validation"
    echo "11: Token Consistency Check"
    echo "12: Check Docker Updates (no pull)"
    echo "13: Truncate Docker Container Logs"
    echo
    echo " C: Clean Screen"
    echo " L: View Logs"
    echo " Q: Quit"
    echo
}

######## MAIN ########

# Standalone modes
# Plex only: same step the scheduled run performs, for an on-demand update
if [[ "$1" == "--update-plex" ]]; then
    init_logging
    echo "Refreshing package lists..."
    if ! sudo apt-get update -y; then
        echo "ERROR: Failed to refresh package lists"
        notify "Plex update aborted: package list refresh failed" "error"
        exit 1
    fi
    update_plex
    exit $?
fi

if [[ "$1" == "--truncate-logs" ]]; then
    init_logging
    truncate_container_logs
    exit 0
fi

if [[ "$1" == "--clean-docker" ]]; then
    init_logging
    clean_docker
    exit 0
fi

# Scheduled mode: run with --scheduled flag for unattended execution
if [[ "$1" == "--scheduled" ]]; then
    init_logging
    echo "Running in scheduled mode..."
    echo
    system_maintenance
    echo
    update_media_tools
    echo
    update_containers
    echo
    clean_docker
    echo
    validate_configs
    echo
    check_token_consistency
    echo
    disk_maintenance
    echo "===== Scheduled maintenance complete: $(date) ====="
    notify "Scheduled maintenance complete" "success"
    exit 0
fi

init_logging

# Interactive mode
while true; do
    show_main_menu
    read -p "Enter selection: " selection
    
    case "$selection" in
        1) system_maintenance ;;
        2) update_media_tools ;;
        3) update_containers ;;
        4) manage_services ;;
        5) disk_maintenance ;;
        6) health_check ;;
        7) check_temperature ;;
        8) check_network ;;
        9) check_processes ;;
        10) validate_configs ;;
        11) check_token_consistency ;;
        12) check_docker_updates ;;
        13) truncate_container_logs ;;
        c|C) clear ;;
        l|L) 
            if [ -f "$LOG_FILE" ]; then
                less "$LOG_FILE"
            else
                echo "No log file available"
            fi
            ;;
        q|Q) 
            echo "Exiting. Goodbye!"
            notify "Maintenance session ended" "success"
            exit 0
            ;;
        *) 
            echo "Invalid option: $selection"
            sleep 1
            ;;
    esac
    
    read -p "Operation complete. Press any key to continue..." -n1 -s
    echo
done
