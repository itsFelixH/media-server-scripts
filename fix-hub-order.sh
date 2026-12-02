#!/bin/bash
# Plex Hub Order Renumbering — repairs collapsed hub_templates."order" values
# ------------------------------------------------------------------------------
# Plex stores the order of a library's collection rows in
#   hub_templates."order"  (SQLite, com.plexapp.plugins.library.db)
# and rewrites that value on every hub move (Kometa `auto_sort_hubs`, or Plex
# Web's drag-and-drop in Manage Recommendations). The server computes each new
# value by *bisection* between the two neighbours. Repeated inserts into the same
# spot exhaust the float precision, so all affected hubs end up on the same value
# (here: 1000.00000000001 … 1000.00000000006). Once values tie the order becomes
# arbitrary, and every further move is computed from a meaningless neighbour, so
# the list drifts instead of sorting.
#
# Symptoms:
#   - Kometa logs "Hub Moved: <title>" for every hub, yet Home/manage order never
#     matches sort_title
#   - a single `PUT /hubs/sections/<key>/manage/<id>/move?after=…` lands the hub
#     anywhere but next to its anchor (HTTP 200, wrong position)
#   - a full library re-run, a Plex restart and a hub re-promotion all reproduce
#     the same wrong order
#
# This script renumbers the custom collection hubs of one or more sections from
# the collections' sort_title (the order Kometa aims for), spreading them evenly
# inside the numeric band already reserved for those hubs so no built-in Plex row
# (Continue Watching, Recently Released, …) is displaced. Bisection then has room
# again and Kometa's hub sort stays stable.
#
# Usage:
#   ./fix-hub-order.sh                            # dry run, sections 4 and 5
#   ./fix-hub-order.sh --section Movies           # dry run, one library
#   ./fix-hub-order.sh --section 4 --apply --yes  # write
#
# Options:
#   -h, --help        Show this help message
#   -q, --quiet       Suppress terminal output (log only)
#   --no-discord      Skip Discord notification
#   --section <k|t>   Library section key ("4") or title ("Movies"); repeatable
#   --db <path>       Override the Plex library DB path
#   --apply           Write the new values (stops/starts Plex); default dry run
#   --yes             Required with --apply
#
# Schedule: manual, only when Home/Recommendation order stopped following sort_title
# See also: docs/plex-hub-order-collapse.md

####### HELP #######
show_help() {
    cat <<'HELP'
Plex Hub Order Renumbering — repairs collapsed hub_templates."order" values.

Usage: fix-hub-order.sh [options]

Reads the custom collection hubs of a library, orders them by collection
sort_title (what Kometa's auto_sort_hubs aims for) and rewrites
hub_templates."order" with evenly spaced values so Plex's bisection-based
move arithmetic works again.

By default nothing is written (dry run). Pass --apply --yes to write; the
script then stops Plex, backs up the library DB, renumbers, restarts Plex and
prints the resulting Home order.

Options:
  -h, --help        Show this help message
  -q, --quiet       Suppress terminal output (log only)
  --no-discord      Skip Discord notification
  --section <k|t>   Library section key ("4") or title ("Movies"); repeatable
  --db <path>       Override the Plex library DB path
  --apply           Write the new order values (stops/starts Plex)
  --yes             Required with --apply

Defaults:
  Sections 4 (Movies) and 5 (TV Shows)
  DB       /var/lib/plexmediaserver/Library/Application Support/Plex Media Server/
           Plug-in Support/Databases/com.plexapp.plugins.library.db

Examples:
  ./fix-hub-order.sh                           # dry run, both libraries
  ./fix-hub-order.sh --section Movies          # dry run, one library
  ./fix-hub-order.sh --section 4 --apply --yes # write
HELP
}

####### ARGUMENT PARSING #######
ORIG_ARGS=("$@")
QUIET=false
NO_DISCORD=false
APPLY=false
ASSUME_YES=false
SECTION_ARGS=()
PLEX_DB=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help) show_help; exit 0 ;;
        -q|--quiet) QUIET=true; shift ;;
        --no-discord) NO_DISCORD=true; shift ;;
        --apply) APPLY=true; shift ;;
        --yes) ASSUME_YES=true; shift ;;
        --section) SECTION_ARGS+=("$2"); shift 2 ;;
        --db) PLEX_DB="$2"; shift 2 ;;
        *) shift ;;
    esac
done

####### CONFIGURATION #######
SCRIPTS_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTS_DIR/config.sh"

SCRIPT_NAME="fix-hub-order.sh"

[ -z "$PLEX_DB" ] && PLEX_DB="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"
[ ${#SECTION_ARGS[@]} -eq 0 ] && SECTION_ARGS=("4" "5")

SQL_TMP="$(mktemp /tmp/fix-hub-order.XXXXXX.sql)"
PLAN_FILE="$(mktemp /tmp/fix-hub-order.XXXXXX.plan)"

# Stopping Plex and writing its SQLite DB needs root. Re-exec once, keeping the
# parsed options and the config environment intact.
if [ "$EUID" -ne 0 ]; then
    rm -f "$SQL_TMP" "$PLAN_FILE"
    if [ "$APPLY" = true ]; then
        echo "Elevating with sudo (Plex is stopped to write the library DB)..."
    else
        echo "Elevating with sudo (the library DB is root-only; nothing is written)..."
    fi
    # config.sh derives $LOG_DIR and the config paths from $HOME, so keep the
    # invoker's HOME instead of sudo's /root.
    exec sudo env HOME="$HOME" bash "$0" "${ORIG_ARGS[@]}"
fi

# Logging starts only once we are root: the elevated re-exec above would
# otherwise open a second log under /root.
mkdir -p "$LOG_DIR/fix-hub-order"
LOG_FILE="$LOG_DIR/fix-hub-order/fix-hub-order_$(date +%Y%m%d_%H%M%S).log"

if [ "$QUIET" = true ]; then
    exec > "$LOG_FILE" 2>&1
else
    exec > >(tee -a "$LOG_FILE") 2>&1
fi

cleanup() {
    rm -f "$SQL_TMP" "$PLAN_FILE"
    [ -n "$SUDO_USER" ] && chown "$SUDO_USER": "$LOG_FILE" 2>/dev/null
}
trap cleanup EXIT

####### DEPENDENCY CHECK #######
MISSING_DEP=()
for dep in jq curl sqlite3 systemctl; do
    command -v "$dep" &>/dev/null || MISSING_DEP+=("$dep")
done
if [ ${#MISSING_DEP[@]} -gt 0 ]; then
    echo "ERROR: Missing required dependencies: ${MISSING_DEP[*]}"
    exit 1
fi
if [ ! -f "$PLEX_DB" ]; then
    echo "ERROR: Plex library DB not found: $PLEX_DB (override with --db)"
    exit 1
fi

####### FUNCTIONS #######
PLEX_HDR=(-H "X-Plex-Token: $PLEX_TOKEN" -H "Accept: application/json")

resolve_section() {
    # Echo the numeric section key for a key ("4") or library title ("Movies")
    local want="$1" key
    [[ "$want" =~ ^[0-9]+$ ]] && { echo "$want"; return 0; }
    key=$(curl -s "${PLEX_HDR[@]}" "$PLEX_URL/library/sections" \
        | jq -r --arg t "$want" '.MediaContainer.Directory[] | select(.title==$t) | .key' 2>/dev/null)
    [ -z "$key" ] && return 1
    echo "$key"
}

hub_rows() {
    # identifier|order|home_visibility for every hub template of a section
    sqlite3 -separator '|' "$PLEX_DB" \
        "SELECT identifier, \"order\", home_visibility FROM hub_templates WHERE section='$1';" 2>/dev/null
}

plan_section() {
    # Print one plan row per custom hub: section|identifier|old order|new order
    local sec="$1" ident od home lo="" hi="" below="" above=""
    local -A CURRENT=() IS_HUB=()
    local -a BUILTIN=() ORDERED=()
    local n i val

    while IFS='|' read -r ident od home; do
        [ -z "$ident" ] && continue
        CURRENT["$ident"]="$od"
        IS_HUB["$ident"]=1
        if [[ "$ident" == custom.collection.* ]]; then
            awk -v a="$lo" -v v="$od" 'BEGIN{exit !(a=="" || v+0<a+0)}' && lo="$od"
            awk -v a="$hi" -v v="$od" 'BEGIN{exit !(a=="" || v+0>a+0)}' && hi="$od"
        else
            BUILTIN+=("$od")
        fi
    done < <(hub_rows "$sec")

    # Collection ratingKeys in sort_title order, read from Plex rather than the DB
    local -a COLLECTIONS=()
    while read -r ident; do
        [ -z "$ident" ] && continue
        COLLECTIONS+=("$ident")
    done < <(curl -s "${PLEX_HDR[@]}" \
        "$PLEX_URL/library/sections/$sec/collections?X-Plex-Container-Size=500" \
        | jq -r --arg p "custom.collection.$sec." \
            '.MediaContainer.Metadata | sort_by(.titleSort // .title)[] | $p + (.ratingKey|tostring)' 2>/dev/null)

    # Target order: collections sorted by sort_title, restricted to existing hubs
    for ident in "${COLLECTIONS[@]}"; do
        [ -n "${IS_HUB[$ident]}" ] && ORDERED+=("$ident")
    done

    n=${#ORDERED[@]}
    if [ "$n" -eq 0 ]; then
        echo "WARNING: section $sec has no custom collection hubs" >&2
        return 1
    fi

    # Keep the new values inside the band already owned by the custom hubs: above
    # the nearest built-in row below them and below the nearest one above them.
    for od in "${BUILTIN[@]}"; do
        awk -v b="$below" -v v="$od" -v lo="$lo" 'BEGIN{exit !(v+0<lo+0 && (b=="" || v+0>b+0))}' && below="$od"
        awk -v a="$above" -v v="$od" -v hi="$hi" 'BEGIN{exit !(v+0>hi+0 && (a=="" || v+0<a+0))}' && above="$od"
    done
    [ -z "$below" ] && below=$(awk -v lo="$lo" 'BEGIN{printf "%.10g", lo-1000}')
    [ -z "$above" ] && above=$(awk -v hi="$hi" 'BEGIN{printf "%.10g", hi+1000}')

    if ! awk -v a="$below" -v b="$above" 'BEGIN{exit !(b+0>a+0)}'; then
        echo "WARNING: section $sec has no numeric room between built-ins ($below .. $above)" >&2
        return 1
    fi

    echo "# section $sec: $n custom hubs, order band $below .. $above" >&2
    for ((i = 0; i < n; i++)); do
        ident="${ORDERED[$i]}"
        val=$(awk -v lo="$below" -v hi="$above" -v n="$n" -v k="$((i + 1))" \
            'BEGIN{printf "%.10g", lo + (hi-lo)*k/(n+1)}')
        printf '%s|%s|%s|%s\n' "$sec" "$ident" "${CURRENT[$ident]}" "$val"
    done
}

apply_plan() {
    # $1 = plan file; stops Plex, backs up the DB, renumbers, restarts Plex
    local plan="$1" sec ident old new backup code i
    {
        echo "BEGIN;"
        while IFS='|' read -r sec ident old new; do
            echo "UPDATE hub_templates SET \"order\" = $new WHERE identifier = '$ident' AND section = '$sec';"
        done < "$plan"
        echo "COMMIT;"
    } > "$SQL_TMP"

    echo
    echo "Stopping $PLEX_SERVICE..."
    if ! systemctl stop "$PLEX_SERVICE"; then
        echo "ERROR: could not stop $PLEX_SERVICE"
        return 1
    fi
    sleep 2

    backup="${PLEX_DB%.db}-huborder-$(date +%Y%m%d-%H%M%S).db"
    if cp "$PLEX_DB" "$backup"; then
        echo "DB backup: $backup"
    else
        echo "ERROR: DB backup failed, aborting"
        systemctl start "$PLEX_SERVICE"
        return 1
    fi

    if ! sqlite3 "$PLEX_DB" < "$SQL_TMP"; then
        echo "ERROR: SQL update failed, restoring backup"
        cp "$backup" "$PLEX_DB"
        systemctl start "$PLEX_SERVICE"
        return 1
    fi

    echo "Starting $PLEX_SERVICE..."
    systemctl start "$PLEX_SERVICE"
    for i in $(seq 1 40); do
        code=$(curl -s -o /dev/null -w '%{http_code}' "$PLEX_URL/identity" 2>/dev/null)
        [ "$code" = "200" ] && break
        sleep 3
    done
    [ "$code" = "200" ] || echo "WARNING: Plex did not answer /identity within 120s"
    return 0
}

verify_section() {
    local sec="$1"
    echo "Home rows for section $sec:"
    curl -s "${PLEX_HDR[@]}" "$PLEX_URL/hubs?count=40" \
        | jq -r --arg p "custom.collection.$sec." \
            '.MediaContainer.Hub[] | select(.hubIdentifier|startswith($p)) | "  " + .title' 2>/dev/null
}

####### MAIN #######
START_TIME=$(date +%s)
echo "=== Plex Hub Order Renumbering ==="
echo "Date: $(date '+%Y-%m-%d %H:%M:%S')"
echo "Mode: $([ "$APPLY" = true ] && echo apply || echo 'dry run')"
echo "DB:   $PLEX_DB"
echo

RESOLVED=()
for want in "${SECTION_ARGS[@]}"; do
    if sec=$(resolve_section "$want"); then
        RESOLVED+=("$sec")
    else
        echo "ERROR: unknown library section: $want"
        exit 1
    fi
done

# "4" and "Movies" resolve to the same key; plan each section once.
UNIQUE=()
declare -A SEEN_SEC=()
for sec in "${RESOLVED[@]}"; do
    [ -n "${SEEN_SEC[$sec]}" ] && continue
    SEEN_SEC[$sec]=1
    UNIQUE+=("$sec")
done
RESOLVED=("${UNIQUE[@]}")

: > "$PLAN_FILE"
for sec in "${RESOLVED[@]}"; do
    plan_section "$sec" >> "$PLAN_FILE"
done

if [ ! -s "$PLAN_FILE" ]; then
    echo "Nothing to plan — no custom collection hubs found."
    exit 1
fi

printf '%-8s %-10s %-20s %s\n' "SECTION" "RATINGKEY" "CURRENT" "NEW"
while IFS='|' read -r sec ident old new; do
    printf '%-8s %-10s %-20s %s\n' "$sec" "${ident##*.}" "$old" "$new"
done < "$PLAN_FILE"

PLANNED=$(wc -l < "$PLAN_FILE")

if [ "$APPLY" != true ]; then
    echo
    echo "Dry run — nothing written. Re-run with --apply --yes to apply."
    discord_notify "success" "Hub order dry run" "Planned $PLANNED hub order values for section(s) ${RESOLVED[*]}; no changes written."
    exit 0
fi

if [ "$ASSUME_YES" != true ]; then
    echo
    echo "Refusing to stop Plex without confirmation. Re-run with --apply --yes."
    exit 1
fi

if ! apply_plan "$PLAN_FILE"; then
    discord_notify "error" "Hub order fix failed" "See $LOG_FILE"
    exit 1
fi

echo
echo "=== New Hub Order ==="
sqlite3 -separator ' | ' "$PLEX_DB" \
    "SELECT section, \"order\", title FROM hub_templates WHERE identifier LIKE 'custom.collection.%' ORDER BY section, \"order\";"
echo
for sec in "${RESOLVED[@]}"; do
    verify_section "$sec"
done

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))
echo
echo "=== Complete ==="
echo "Duration: ${DURATION}s"
echo "Log: $LOG_FILE"

discord_notify "success" "Hub Order Renumbered" "$PLANNED hub order values rewritten for section(s) ${RESOLVED[*]}; Plex restarted."

