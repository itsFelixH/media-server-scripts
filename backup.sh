#!/bin/bash
# Plex Media Server Stack - Config Backup
# Backs up all critical configuration files to /mnt/Media/backups/
# Run weekly via crontab or maintenance script.
#
# Usage:
#   ./backup.sh [options]
#
# Options:
#   -h, --help        Show this help message
#   -q, --quiet       Suppress terminal output (log only)
#   --no-discord      Skip Discord notifications

####### HELP #######
show_help() {
    cat <<'HELP'
Config Backup — Backs up all critical configuration files and databases.

Usage: backup.sh [options]

Backs up Kometa, UMTK, ImageMaid, AURA, Floppy (PostgreSQL dump), and Docker
compose files with atomic SQLite online backups to
<backups>/<hostname>-backup-YYYYMMDD.zip

Every archive is checked against a required-artifact manifest and a status
report is written to <backups>/.last-backup.json (read by healthcheck + PiBoard).

Options:
  -h, --help        Show this help message
  -q, --quiet       Suppress terminal output (log only)
  --no-discord      Skip Discord notifications

Schedule: Sundays at 01:00 via crontab
Retention: configured via retention_days in config.yml
HELP
}

####### ARGUMENT PARSING #######
QUIET=false
NO_DISCORD=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit 0 ;;
        -q|--quiet) QUIET=true; shift ;;
        --no-discord) NO_DISCORD=true; shift ;;
        *) shift ;;
    esac
done

####### CONFIGURATION #######
SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTS_DIR/config.sh"

LOG_FILE="$LOG_DIR/backup/backup_$(date +%Y%m%d_%H%M%S).log"
mkdir -p "$LOG_DIR/backup"

# Redirect output
if [ "$QUIET" = true ]; then
    exec > "$LOG_FILE" 2>&1
else
    exec > >(tee -a "$LOG_FILE") 2>&1
fi

DATE=$(date +%Y%m%d)
BACKUP_FILE="$BACKUP_DIR/${SERVER_HOSTNAME}-backup-${DATE}.zip"
KEEP_DAYS=$RETENTION_BACKUPS_DAYS

####### DEPENDENCY CHECK #######
MISSING_DEPS=()
command -v zip &>/dev/null || MISSING_DEPS+=("zip")
command -v unzip &>/dev/null || MISSING_DEPS+=("unzip")
command -v jq &>/dev/null || MISSING_DEPS+=("jq")
command -v curl &>/dev/null || MISSING_DEPS+=("curl")
command -v sqlite3 &>/dev/null || MISSING_DEPS+=("sqlite3")

if [ ${#MISSING_DEPS[@]} -gt 0 ]; then
    echo "ERROR: Missing required dependencies:"
    for dep in "${MISSING_DEPS[@]}"; do echo "  - $dep"; done
    exit 1
fi

####### FUNCTIONS #######
SCRIPT_NAME="backup.sh"

# Helper: atomic SQLite online backup
backup_sqlite_db() {
    local src_db="$1"
    local dst_db="$2"
    local label="$3"

    [ ! -f "$src_db" ] && return 0
    echo "Collecting $label database (atomic SQLite online backup)..."
    mkdir -p "$(dirname "$dst_db")"

    if command -v sqlite3 &>/dev/null; then
        if sqlite3 "$src_db" ".backup '$dst_db'" 2>/dev/null; then
            local sz
            sz=$(du -h "$dst_db" 2>/dev/null | cut -f1)
            echo "  [✓] $label online backup created ($sz)"
            return 0
        fi
    fi
    echo "  [!] sqlite3 online backup failed, falling back to file copy"
    cp "$src_db" "$dst_db" 2>/dev/null
}

# Helper: copy a SQLite database out of a running container
# The NetBird image ships no sqlite3 binary and its volume directory under
# /var/lib/docker/volumes is root-only, so the file is copied through the Docker API.
backup_container_sqlite() {
    local container="$1"
    local src="$2"
    local dst="$3"
    local label="$4"

    command -v docker &>/dev/null || return 0
    mkdir -p "$(dirname "$dst")"
    docker cp "$container:$src" "$dst" 2>/dev/null || return 0
    # Preserve an accompanying write-ahead log / shared-memory file if present
    docker cp "$container:$src-wal" "$dst-wal" 2>/dev/null
    docker cp "$container:$src-shm" "$dst-shm" 2>/dev/null

    local sz check
    sz=$(du -h "$dst" 2>/dev/null | cut -f1)
    check=$(sqlite3 "$dst" 'PRAGMA quick_check;' 2>/dev/null | head -1)
    if [ "$check" = "ok" ]; then
        echo "  [✓] $label copied from $container ($sz, integrity ok)"
    else
        echo "  [!] $label copied from $container ($sz) but quick_check returned '${check:-error}'"
    fi
}

####### MAIN #######
START_TIME=$(date +%s)
echo "=== Config & Database Backup ==="
echo "Date: $(date '+%Y-%m-%d %H:%M:%S')"
echo

# Create backup directory if needed
mkdir -p "$BACKUP_DIR"

# Check if backup drive is mounted
BACKUP_MOUNT=$(df "$BACKUP_DIR" 2>/dev/null | awk 'NR==2 {print $6}')
if [ "$BACKUP_MOUNT" = "/" ] && [[ "$BACKUP_DIR" == /mnt/* || "$BACKUP_DIR" == /media/* ]]; then
    echo "[✗] Backup destination $BACKUP_DIR is not mounted. Backup aborted."
    discord_notify "error" "❌ Backup Failed" "Backup destination not mounted."
    exit 1
fi

echo "Destination: $BACKUP_FILE"
echo

# Create a temporary directory for backup staging
TEMP_DIR=$(mktemp -d)
trap "rm -rf $TEMP_DIR" EXIT

# Create directory structure in temp location
mkdir -p "$TEMP_DIR"/{kometa/{config,scripts},UMTK/config,ImageMaid/config,docker}

# --- Kometa config ---
echo "Collecting Kometa config..."
cp "$KOMETA_CONFIG"/*.yml "$TEMP_DIR/kometa/config/" 2>/dev/null
if find "$METADATA_DIR" -name "*.yml" 2>/dev/null | grep -q .; then
    cp -r "$METADATA_DIR" "$TEMP_DIR/kometa/config/" 2>/dev/null
fi

# --- Scripts config ---
echo "Collecting scripts config..."
cp "$SCRIPTS_DIR/config.yml" "$TEMP_DIR/kometa/scripts/" 2>/dev/null
cp "$SCRIPTS_DIR/encode-exclude.txt" "$TEMP_DIR/kometa/scripts/" 2>/dev/null

# --- UMTK/TSSK ---
echo "Collecting UMTK config..."
cp "$UMTK_CONFIG_DIR"/*.yml "$TEMP_DIR/UMTK/config/" 2>/dev/null

# --- ImageMaid ---
echo "Collecting ImageMaid config..."
cp "$IMAGEMAID_CONFIG_DIR/.env" "$TEMP_DIR/ImageMaid/config/" 2>/dev/null

# --- Docker compose files ---
echo "Collecting Docker compose files..."
for compose_path in "${COMPOSE_FILES[@]}"; do
    if [ -f "$compose_path" ]; then
        # Preserve directory context in the archive (use parent folder name)
        dir_name=$(basename "$(dirname "$compose_path")")
        mkdir -p "$TEMP_DIR/docker/$dir_name"
        cp "$compose_path" "$TEMP_DIR/docker/$dir_name/" 2>/dev/null
    fi
done

# --- Caddy ingress config ---
# The routing table is a bind-mounted file in the same directory as the compose
# file, so it never lands in a Docker volume and would vanish with the host.
EDGE_DIR="$HOME/docker/edge"
if [ -f "$EDGE_DIR/Caddyfile" ]; then
    echo "Collecting Caddy ingress config..."
    mkdir -p "$TEMP_DIR/docker/edge"
    cp "$EDGE_DIR/Caddyfile" "$TEMP_DIR/docker/edge/" 2>/dev/null
    [ -f "$EDGE_DIR/patch-adguard-rewrites.py" ] && \
        cp "$EDGE_DIR/patch-adguard-rewrites.py" "$TEMP_DIR/docker/edge/" 2>/dev/null
fi

# --- PiBoard site files ---
PIBOARD_DIR="$HOME/docker/piboard"
if [ -d "$PIBOARD_DIR/site" ]; then
    echo "Collecting PiBoard site files..."
    mkdir -p "$TEMP_DIR/docker/piboard"
    cp -r "$PIBOARD_DIR/site" "$TEMP_DIR/docker/piboard/" 2>/dev/null
    cp "$PIBOARD_DIR/nginx.conf" "$TEMP_DIR/docker/piboard/" 2>/dev/null
fi

# --- Calendar Bot files ---
CALENDAR_BOT_DIR="$HOME/docker/calendar-bot"
if [ -d "$CALENDAR_BOT_DIR" ]; then
    echo "Collecting Calendar Bot files..."
    mkdir -p "$TEMP_DIR/docker/calendar-bot"
    [ -f "$CALENDAR_BOT_DIR/bot_runner.js" ] && cp "$CALENDAR_BOT_DIR/bot_runner.js" "$TEMP_DIR/docker/calendar-bot/" 2>/dev/null
    [ -f "$CALENDAR_BOT_DIR/.env" ] && cp "$CALENDAR_BOT_DIR/.env" "$TEMP_DIR/docker/calendar-bot/" 2>/dev/null
fi

# --- Home Assistant, Matter & Thread Mesh Stack ---
HA_BASE_DIR="$HOME/docker/homeassistant"
if [ -d "$HA_BASE_DIR" ]; then
    echo "Collecting Home Assistant, Matter & Thread configs..."
    mkdir -p "$TEMP_DIR/docker/homeassistant/config"
    cp "$HA_BASE_DIR/config"/*.yaml "$TEMP_DIR/docker/homeassistant/config/" 2>/dev/null
    [ -f "$HA_BASE_DIR/config/secrets.yaml" ] && cp "$HA_BASE_DIR/config/secrets.yaml" "$TEMP_DIR/docker/homeassistant/config/" 2>/dev/null
    if [ -d "$HA_BASE_DIR/config/.storage" ]; then
        mkdir -p "$TEMP_DIR/docker/homeassistant/config/.storage"
        cp -r "$HA_BASE_DIR/config/.storage"/* "$TEMP_DIR/docker/homeassistant/config/.storage/" 2>/dev/null
    fi
    if [ -d "$HA_BASE_DIR/matter-data" ]; then
        mkdir -p "$TEMP_DIR/docker/homeassistant/matter-data"
        cp -r "$HA_BASE_DIR/matter-data"/* "$TEMP_DIR/docker/homeassistant/matter-data/" 2>/dev/null
    fi
    if [ -d "$HA_BASE_DIR/otbr-data" ]; then
        mkdir -p "$TEMP_DIR/docker/homeassistant/otbr-data"
        cp -r "$HA_BASE_DIR/otbr-data"/* "$TEMP_DIR/docker/homeassistant/otbr-data/" 2>/dev/null
    fi
fi

# --- Crontab ---
echo "Collecting crontab..."
crontab -l > "$TEMP_DIR/crontab.txt" 2>/dev/null

# --- AURA config & database ---
AURA_CONFIG_DIR="$HOME/docker/aura/config"
if [ -d "$AURA_CONFIG_DIR" ]; then
    echo "Collecting AURA config..."
    mkdir -p "$TEMP_DIR/docker/aura/config"
    [ -f "$AURA_CONFIG_DIR/config.yaml" ] && cp "$AURA_CONFIG_DIR/config.yaml" "$TEMP_DIR/docker/aura/config/" 2>/dev/null
    [ -f "$AURA_CONFIG_DIR/config.yml" ] && cp "$AURA_CONFIG_DIR/config.yml" "$TEMP_DIR/docker/aura/config/" 2>/dev/null
    if [ -f "$AURA_CONFIG_DIR/AURA.db" ]; then
        backup_sqlite_db "$AURA_CONFIG_DIR/AURA.db" "$TEMP_DIR/docker/aura/config/AURA.db" "AURA"
    fi
fi

# --- Floppy database ---
# Floppy migrated from SQLite to PostgreSQL on 2026-11-27. The bundled image runs
# PostgreSQL 18 on a private unix socket (/run/floppy-pg) with no TCP listener, so
# pg_dump has to run inside the container. `pg_dump -Fc` produces a consistent
# logical dump while the app is live — copying pgdata/ would capture torn pages.
FLOPPY_DIR="$HOME/docker/floppy"
FLOPPY_DUMP_BYTES=0
FLOPPY_DUMP_STATUS="not collected"
if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx floppy; then
    mkdir -p "$TEMP_DIR/docker/floppy"
    echo "Collecting Floppy PostgreSQL dump..."
    if timeout 300 docker exec floppy pg_dump -h /run/floppy-pg -U floppy -d floppy \
            -Fc -Z6 > "$TEMP_DIR/docker/floppy/floppy.dump" 2>"$TEMP_DIR/.floppy-pg-dump.err"; then
        FLOPPY_DUMP_BYTES=$(stat -c %s "$TEMP_DIR/docker/floppy/floppy.dump" 2>/dev/null || echo 0)
        if [ "${FLOPPY_DUMP_BYTES:-0}" -lt 1048576 ]; then
            # A healthy database is ~20 MB; a few KB means the dump failed silently.
            FLOPPY_DUMP_STATUS="suspiciously small (${FLOPPY_DUMP_BYTES} bytes)"
            echo "  [!] Floppy dump is suspiciously small (${FLOPPY_DUMP_BYTES} bytes)"
        else
            FLOPPY_DUMP_STATUS="ok"
            echo "  [✓] Floppy PostgreSQL dump created ($(du -h "$TEMP_DIR/docker/floppy/floppy.dump" | cut -f1))"
        fi
    else
        FLOPPY_DUMP_STATUS="pg_dump failed"
        echo "  [✗] Floppy PostgreSQL dump FAILED: $(head -1 "$TEMP_DIR/.floppy-pg-dump.err" 2>/dev/null)"
        rm -f "$TEMP_DIR/docker/floppy/floppy.dump"
    fi
    rm -f "$TEMP_DIR/.floppy-pg-dump.err"

    # Floppy data dir top level files (DB secret + integrity files), logs excluded
    if [ -d "$FLOPPY_DIR/data" ]; then
        mkdir -p "$TEMP_DIR/docker/floppy/data"
        find "$FLOPPY_DIR/data" -maxdepth 1 -type f \
            -exec cp {} "$TEMP_DIR/docker/floppy/data/" \; 2>/dev/null
    fi
fi

# --- Floppy SQLite database (pre-2026-11-27 installs only) ---
FLOPPY_DB="$FLOPPY_DIR/data/db.sqlite3"
if [ -f "$FLOPPY_DB" ]; then
    mkdir -p "$TEMP_DIR/docker/floppy"
    backup_sqlite_db "$FLOPPY_DB" "$TEMP_DIR/docker/floppy/db.sqlite3" "Floppy (legacy SQLite)"
fi

# --- NetBird control plane (management store + embedded IdP + server config) ---
# store.db holds peers, groups, policies, networks/routes and setup keys; idp.db
# holds the embedded-IdP accounts (admin password hash, MFA enrollment). Losing
# either means re-enrolling every peer, so both are captured on every run.
# The multi-megabyte GeoIP/GeoNames caches in the same volume are intentionally skipped.
NETBIRD_DIR="${NETBIRD_DIR:-$HOME/docker/netbird}"
NETBIRD_CONTAINER="${NETBIRD_CONTAINER:-netbird-server}"
NETBIRD_BACKED_UP=false
if command -v docker &>/dev/null && docker inspect "$NETBIRD_CONTAINER" &>/dev/null; then
    backup_container_sqlite "$NETBIRD_CONTAINER" "/var/lib/netbird/store.db" \
        "$TEMP_DIR/docker/netbird/store.db" "NetBird management store"
    backup_container_sqlite "$NETBIRD_CONTAINER" "/var/lib/netbird/idp.db" \
        "$TEMP_DIR/docker/netbird/idp.db" "NetBird embedded IdP"
    if [ -f "$NETBIRD_DIR/config.yaml" ]; then
        cp "$NETBIRD_DIR/config.yaml" "$TEMP_DIR/docker/netbird/config.yaml" 2>/dev/null \
            && echo "  [✓] NetBird server config copied"
    fi
    [ -f "$TEMP_DIR/docker/netbird/store.db" ] && NETBIRD_BACKED_UP=true
fi

echo

# Create main config backup zip
echo "Creating archive..."
ARCHIVE_VALID=false
FILE_COUNT=0
SIZE_BYTES=0
PREV_SIZE_BYTES=0
MISSING_ARTIFACTS=()
if cd "$TEMP_DIR" && zip -rq "$BACKUP_FILE" . ; then
    SIZE=$(du -h "$BACKUP_FILE" | cut -f1)
    SIZE_BYTES=$(stat -c %s "$BACKUP_FILE" 2>/dev/null || echo 0)
    echo "[✓] Backup created: $BACKUP_FILE ($SIZE)"

    # Verify backup integrity
    if unzip -tq "$BACKUP_FILE" >/dev/null 2>&1; then
        ARCHIVE_VALID=true
        FILE_COUNT=$(unzip -l "$BACKUP_FILE" 2>/dev/null | tail -1 | awk '{print $2}')
        echo "[✓] Verified: $FILE_COUNT files, archive is valid"
    else
        echo "[✗] Verification FAILED — archive may be corrupt"
        discord_notify "warning" "⚠️ Backup Warning" "Archive created ($SIZE) but verification failed."
    fi

    # Verify the archive *contents*, not just its ZIP structure: a structurally
    # valid archive can still be missing a whole database. That is exactly how the
    # Floppy database stayed unbacked-up between the 2026-11-27 PostgreSQL
    # migration and 2026-12-01 while every run reported "Verified".
    ARCHIVE_ENTRIES=$(unzip -Z1 "$BACKUP_FILE" 2>/dev/null)
    for required_artifact in \
        "kometa/config/config.yml" \
        "kometa/scripts/config.yml" \
        "crontab.txt" \
        "docker/edge/Caddyfile" \
        "docker/aura/config/AURA.db"
    do
        grep -qx "$required_artifact" <<< "$ARCHIVE_ENTRIES" || MISSING_ARTIFACTS+=("$required_artifact")
    done
    # NetBird: only required on hosts that actually run the control plane
    if [ "$NETBIRD_BACKED_UP" = true ]; then
        for required_artifact in "docker/netbird/store.db" "docker/netbird/idp.db"; do
            grep -qx "$required_artifact" <<< "$ARCHIVE_ENTRIES" || MISSING_ARTIFACTS+=("$required_artifact")
        done
    fi
    # Floppy: PostgreSQL dump or (legacy) SQLite DB — at least one must be present
    if ! grep -qE '^docker/floppy/(floppy\.dump|db\.sqlite3)$' <<< "$ARCHIVE_ENTRIES"; then
        MISSING_ARTIFACTS+=("docker/floppy/floppy.dump")
    fi

    if [ ${#MISSING_ARTIFACTS[@]} -gt 0 ]; then
        echo "[✗] Manifest check FAILED — missing: ${MISSING_ARTIFACTS[*]}"
        discord_notify "error" "❌ Backup Incomplete" \
            "Archive is valid but misses required artifacts: ${MISSING_ARTIFACTS[*]}"
    else
        echo "[✓] Manifest check passed (all required artifacts present)"
    fi

    # Size sanity: a sudden shrink means data silently dropped out of the archive
    PREV_ARCHIVE=$(ls -t "$BACKUP_DIR/${SERVER_HOSTNAME}-backup-"*.zip 2>/dev/null | grep -vxF "$BACKUP_FILE" | head -1)
    [ -n "$PREV_ARCHIVE" ] && PREV_SIZE_BYTES=$(stat -c %s "$PREV_ARCHIVE" 2>/dev/null || echo 0)
    if [ "${PREV_SIZE_BYTES:-0}" -gt 0 ]; then
        size_delta_pct=$(( (SIZE_BYTES - PREV_SIZE_BYTES) * 100 / PREV_SIZE_BYTES ))
        if [ "$size_delta_pct" -lt "-$THRESH_BACKUP_SIZE_DRIFT_PCT" ]; then
            echo "[!] Archive shrank ${size_delta_pct#-}% vs. the previous backup"
            discord_notify "warning" "⚠️ Backup Shrank" \
                "New archive is ${size_delta_pct#-}% smaller than the previous one ($SIZE vs. $(du -h "$PREV_ARCHIVE" | cut -f1)). Verify expected artifacts."
        fi
    fi
else
    echo "[✗] Backup failed (zip error)"
    discord_notify "error" "❌ Backup Failed" "zip command failed. Check disk space and permissions."
    exit 1
fi

# --- Machine-readable status (consumed by healthcheck.sh and PiBoard) ---
STATUS_FILE="$BACKUP_DIR/.last-backup.json"
if jq -n \
    --arg ts "$(date -Iseconds)" \
    --arg host "$SERVER_HOSTNAME" \
    --arg archive "$(basename "$BACKUP_FILE")" \
    --argjson size_bytes "${SIZE_BYTES:-0}" \
    --argjson files "${FILE_COUNT:-0}" \
    --argjson duration_s "$(( $(date +%s) - START_TIME ))" \
    --argjson floppy_dump_bytes "${FLOPPY_DUMP_BYTES:-0}" \
    --arg floppy_dump "$FLOPPY_DUMP_STATUS" \
    --argjson archive_valid "$ARCHIVE_VALID" \
    --argjson prev_size_bytes "${PREV_SIZE_BYTES:-0}" \
    --argjson missing "$(printf '%s\n' "${MISSING_ARTIFACTS[@]}" | jq -R . | jq -s 'map(select(length > 0))')" \
    '{
        timestamp: $ts,
        hostname: $host,
        archive: $archive,
        size_bytes: $size_bytes,
        files: $files,
        duration_s: $duration_s,
        floppy_dump_bytes: $floppy_dump_bytes,
        floppy_dump_status: $floppy_dump,
        archive_valid: $archive_valid,
        previous_size_bytes: $prev_size_bytes,
        missing_artifacts: $missing,
        ok: ($archive_valid and (($missing | length) == 0))
    }' > "$STATUS_FILE.tmp" 2>/dev/null; then
    mv "$STATUS_FILE.tmp" "$STATUS_FILE"
else
    rm -f "$STATUS_FILE.tmp"
    echo "[!] Could not write status file $STATUS_FILE"
fi

# --- Cleanup old backups ---
DELETED=$(find "$BACKUP_DIR" -name "${SERVER_HOSTNAME}-backup-*.zip" -mtime +$KEEP_DAYS -delete -print | wc -l)
if [ "$DELETED" -gt 0 ]; then
    echo "[✓] Cleaned up $DELETED old backup(s) (older than $KEEP_DAYS days)"
fi

# --- Summary ---
END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

echo
echo "=== Backup Complete ==="
echo "Duration: ${DURATION}s"
echo "Archive: $BACKUP_FILE ($SIZE)"
echo "Log: $LOG_FILE"

# Discord notification
discord_notify "success" "💾 Backup Complete" "$SIZE · $FILE_COUNT files · Floppy dump: $FLOPPY_DUMP_STATUS"
