# Media Server Scripts

Maintenance and monitoring scripts for a [Plex](https://www.plex.tv/) media server stack running on a Raspberry Pi (or any Linux box). Handles health checks, backups, library reporting, media analysis, and scheduled maintenance.

## The Stack

| Service | What it does | Schedule | Links |
|---------|-------------|----------|-------|
| [Plex](https://www.plex.tv/) | Media streaming server | Always running | [Support](https://support.plex.tv/) |
| [Kometa](https://github.com/Kometa-Team/Kometa) | Metadata, collections, and overlay management for Plex | Daily at 05:00 (internal scheduler) | [Wiki](https://kometa.wiki/en/latest/) |
| [UMTK](https://github.com/netplexflix/Upcoming-Movies-TV-Shows-for-Kometa) | Upcoming movies/TV shows + TV show status overlays for Kometa | Daily at 02:00 (Docker internal cron) | [Docs](https://github.com/netplexflix/Upcoming-Movies-TV-Shows-for-Kometa) |
| [Floppy](https://github.com/dannyvfilms/Floppy) | Self-hosted media tracker | Always running (Docker) | [GitHub](https://github.com/dannyvfilms/Floppy) |
| [Simkl](https://simkl.com/) | External media tracker (cloud) | Always running (Plex webhook) | [Docs](https://simkl.com/apps/plex/) |
| [ImageMaid](https://github.com/Kometa-Team/ImageMaid) | Plex metadata image cleanup and DB optimization | Weekly Sundays at 07:00 (Docker internal) | [GitHub](https://github.com/Kometa-Team/ImageMaid) |
| [Radarr](https://radarr.video/) | Movie management and downloads | Always running (Docker) | |
| [Sonarr](https://sonarr.tv/) | TV show management and downloads | Always running (Docker) | |
| [Bazarr](https://bazarr.media/) | Subtitle downloads | Always running (Docker) | |
| [AURA](https://github.com/mediux-team/AURA) | Artwork management via [MediUX](https://mediux.pro/) | Always running (Docker), AutoDownload daily at 04:00 | [Docs](https://mediux-team.github.io/AURA/) |

The scripts monitor, maintain, and report on this stack. They don't replace any of these tools — they wrap around them to keep everything healthy and give you visibility into your library.

## Quick Start

```bash
# 1. Clone the repo
git clone git@github.com:itsFelixH/media-server-scripts.git ~/kometa/scripts
cd ~/kometa/scripts

# 2. Create your config from the template
cp config.yml.template config.yml

# 3. Fill in your values (see Configuration section below)
nano config.yml

# 4. Test a script
bash healthcheck.sh
```

## Requirements

- **OS**: Linux (tested on Raspberry Pi OS / Debian)
- **Shell**: Bash
- **Core tools**: `jq`, `curl`
- **Media analysis**: `ffprobe` (from ffmpeg)
- **Metadata audit**: `python3`, `python3-yaml`
- **Docker**: For container management (Kometa, UMTK, ImageMaid, Radarr, Sonarr, Bazarr, etc.)
- **systemd**: For service monitoring (Plex)

---

## Nightly run order (UMTK → overlay repair → Kometa)

UMTK generates the overlay files *inside its own container*, so the jobs around it are
ordered deliberately — Kometa aborts a run when a referenced overlay file is missing or
parses to an empty `overlays:` block:

| Time (UTC) | Job | Why it matters |
|------------|-----|----------------|
| 01:00 | `umtk` container (`CRON=0 2 * * *`, `TZ=Europe/Berlin`, ~6 s runtime) | Writes `~/UMTK/kometa/*_OVERLAYS.yml` incl. the TSSK `label.not` filters |
| 01:05 | `fix-umtk-overlays.sh` (cron `5 1 * * *`) | Rewrites empty placeholders, replaces the undefined `RequestNeeded` label filter with `Coming Soon` |
| 04:00 | `kometa` container (`05:00` Europe/Berlin) | Consumes the repaired overlays |

UMTK runs a second time at 15:00 UTC (16:00 Berlin) for the evening Kometa pass, and the
sanitiser follows at 15:05 UTC (`5 15 * * *`). The five-minute gap is deliberate: the
files are repaired before the next Kometa read, and `healthcheck.sh` skips overlay files
younger than `UMTK_OVERLAY_GRACE_MIN` (10 min, `config.sh`) so its half-hourly run no
longer races the UMTK pass and reports a false "auto-repaired" warning. Anything still
unloadable after that grace window is repaired by the healthcheck itself, so a missed
cron run still heals within half an hour.

---

## Scripts Overview

| Script | Purpose | Schedule |
|--------|---------|----------|
| `healthcheck.sh` | Monitor services, disk, memory, temperature, APIs, Plex smart-filter server ids | Every 30 min |
| `piboard-data.sh` | PiBoard data (system stats, services, last runs, network) | Every 1 min |
| `maintenance.sh` | System updates (incl. Plex via `repo.plex.tv`), Docker updates/prune, log rotation, config + token validation | Mondays 06:00 |
| `backup.sh` | Archive all configs to media drive | Sundays 01:00 |
| `archive-reports.sh` | Copy changed reports to archive with date stamps | Daily 05:30 |
| `library-catalog.sh` | Snapshot library contents with diff tracking | Sundays 01:30 |
| `metadata-audit.sh` | Audit Plex artwork health & AURA/MediUX set coverage | Sundays 02:00 |
| `encode-queue.sh` | Find re-encoding candidates | 1st of month |
| `episode-gaps.sh` | Find TV shows with missing episodes vs TMDB | Sundays 03:00 |
| `storage-report.sh` | Disk usage breakdown by folder/codec/resolution (both libraries) | 28th of month |
| `plex-vs-arrs.sh` | Compare Plex library against Radarr/Sonarr | Sundays 02:30 |
| `fix-umtk-overlays.sh` | Rewrite empty UMTK overlay placeholders and replace undefined label filters so Kometa can load them | Daily 01:05 & 15:05 UTC (5 min after each UMTK run) |
| `media-analyzer.sh` | Filter/analyze video files by codec, resolution, size | Manual |
| `runkometa.sh` | Interactive Kometa runner with library/mode selection | Manual |
| `piboard-api.py` | PiBoard action button API server (port 5052) | Always running (systemd) |
| `plex-hub-renumber.py` | Re-space the custom collection hubs into the Plex Home band `1000 … 2000` (dry run by default; `--apply` stops Plex, backs up the DB, renumbers, restarts) | Manual |
| `plex-smart-filter-repair.py` | Rewrite smart-collection / smart-playlist filter URIs that still point at a retired Plex `machineIdentifier` (dry run by default; `--apply` rewrites and re-verifies every item count) | Manual |
| `import-plex-history-to-tautulli.py` | Rebuild Tautulli history from Plex's own view log so Plex-Wrapped covers the months before Tautulli existed (dry run by default; `--apply` with the container stopped imports, skipping bulk "mark as watched" clusters) | Manual |

All scripts support `-h`/`--help` and `--no-discord`.
Scripts with terminal output support `-q`/`--quiet` for cron use.

---

## Script Details

<details>
<summary><strong>healthcheck.sh</strong> — system & stack monitoring</summary>

Monitors system resources and service health. Runs silently, logs output, and sends Discord alerts on failures.

#### Checks performed

- **Services**: Plex (`plexmediaserver`), Kometa, UMTK, ImageMaid, Floppy, PiBoard, Radarr, Sonarr, Bazarr, AURA, smart-home stack (Home Assistant, Matter Server, OpenThread Border Router) — `systemctl --user` units (`piboard-api`) are resolved as well as system units
- **APIs / HTTP probes**: driven by `services.http_probes` in `config.yml`, not hardcoded — Plex, Radarr, Sonarr, Bazarr, UMTK, Home Assistant (`:8123`), Matter Server (`:5580`), the NetBird dashboard (ingress-served, `https://netbird.felix-ho.de`), the `edge` ingress chain (`https://piboard.felix-ho.de`, i.e. Traefik → `edge` → `:5051`), plus optional remote probes (`origin=remote`) whose failures are warnings only. A probe with a `gate` (container name) is skipped while that container is down, because the container check already reports it. The ingress probes exist because every port-less `https://<service>.felix-ho.de` link depends on two containers (`netbird-traefik`, `edge`) that no port check touches
- **Plex remote access**: `GET /myplex/account` with the Plex token — an empty `mappingError` (with `mappingState: mapped`) is the "fully accessible outside your network" state; a non-empty `mappingError` (`unreachable`, `not_mapped`) means the forwarded port (TCP 32400) is not reachable from the internet
- **Plex smart-filter server ids**: every smart collection/playlist stores its filter as one absolute `server://<machineIdentifier>/…` URI, so a regenerated Plex id leaves each older filter pointing at a server that no longer exists — `childCount` still looks healthy, `/children` returns nothing and the Home row silently disappears (2026-11-22: 24 collections, every "added" hub). The guard reads the current id from `/identity`, compares the `content` prefix of every movie/show collection plus smart playlist, and reports the count with a `STALE-FILTER:` detail block (title + stale id) in `logs/healthcheck/`; repair is `plex-smart-filter-repair.py --apply` **followed by a Plex restart**, because the cached hubs keep `size=0` until Plex reloads. Unreadable collection lists are warnings, never a silent pass
- **UPnP port forwards**: `services.upnp_forwards` lists the mappings the router must hold (`tcp|32400|…`, `tcp|443|…`, `udp|3478|…`). A FRITZ!Box IGD reconnect drops UPnP-created mappings — on 2026-12-10 all three vanished at once, breaking Plex remote access and the mesh control plane while every LAN check stayed green. healthcheck compares that list against `upnpc -l` and, when an entry is missing, re-runs `services.upnp_heal_unit` (`netbird-upnp.service`, re-asserted every 15 min by its timer) before reporting: only a refused mapping escalates to an error; a stopped healer is a warning, and healthcheck then re-adds the remaining entries itself with `upnpc -a`, so a dead timer widens the heal window instead of disabling it
- **NetBird control-plane DNS**: `services.netbird_control_dns` lists `name|IP` pairs that must resolve on the host. Without the `/etc/hosts` line the agent falls through to public DNS, dials the WAN IP and dies with "no route to host" — which no restart can repair, yet restarts were the only response on 2026-12-05 and 2026-12-10 (24+ futile cycles each). healthcheck resolves every name *before* the connect check, appends the missing line itself, flushes the resolver cache, and skips the restart while DNS is still wrong
- **Disk**: Mount check (`/mnt/Media`), disk usage percentage with a warning tier for the media drive (`THRESH_DISK_MEDIA_WARN`)
- **Disk health (SMART)**: `smartctl -j -H -A -d sat /dev/sda` — overall pass/fail, temperature (`THRESH_SMART_TEMP_WARN`), reallocated sectors and pending sectors. The external USB HDD has no redundancy, so SMART is the only early warning before data loss. `smartctl` ships in `/usr/sbin`, which is **not** on cron's minimal `PATH`, so `config.sh` exports an extended `PATH` (otherwise the whole SMART block plus its `command -v smartctl` guard silently no-ops under cron while passing in an SSH session)
- **Hardware**: CPU temperature (Raspberry Pi `vcgencmd` or `/sys/class/thermal/`), RAM usage
- **Network**: Internet connectivity ping
- **LAN DNS resolver**: `dig @<dns_resolver> <dns_test_name>` must return the expected A record
  (`dns_expect`) — an HTTP probe of the AdGuard UI on `lumos` stays green while the resolver on port
  53 is dead, and the wildcard CNAME lingers after a per-host rewrite is lost
- **Containers**: running/health state with auto-restart, plus restarts *since the previous check* (baseline in `logs/healthcheck/.container-restart-counts`) so a single past crash loop does not warn forever. A down container is restarted through compose using the project directory and service name from its own `com.docker.compose.*` labels (convention fallback: `~/docker/<container>`), so multi-container stacks (NetBird control plane, smart-home stack, Floppy Redis) and stacks outside `~/docker` (`~/git/homeboard`) need no hardcoded name mapping. `edge` (the Caddy ingress), `homeboard` and the three NetBird containers carry **no Docker healthcheck** of their own, so for them the running state plus the ingress probes are the only signal
- **Scheduled tasks**: recency of every cron-driven script and container-internal schedule — a task that has never logged or overran its window (`THRESH_TASK_STALE_MIN`, ~26 h) is reported instead of failing silently
- **Report freshness**: report-producing tasks (`metadata-audit`, `library-catalog`, `episode-gaps`, `plex-vs-arrs`, `encode-queue`, `storage-report`) must also leave a fresh `reports/*.json` — a log file only proves a script started, so a run that crashes after its first log line (`metadata-audit.sh` died on a renamed AURA column for two runs) stayed invisible; weekly reports get the 8-day window, monthlies a full cycle
- **PiBoard data heartbeat**: `system-status.json` freshness (`THRESH_PIBOARD_DATA_STALE_MIN`); a stale collector is re-run once on the spot before it is reported
- **Backup verification**: archive age (`THRESH_BACKUP_MAX_AGE_DAYS`), size drift (`THRESH_BACKUP_SIZE_DRIFT_PCT`) and a *content* manifest — the ZIP integrity check alone once stayed green while the Floppy database was missing entirely
- **Floppy database**: internal PostgreSQL dump freshness, because Floppy writes its own dump independently of `backup.sh`
- **UMTK overlays**: every `/umtk/*.yml` referenced by the Kometa config exists, and no `*_OVERLAYS.yml` is empty or has an empty `overlays:` block (`overlays: {}`, `overlays: []`, bare key, comment-only) — repaired on the spot via `fix-umtk-overlays.sh`. Files younger than `UMTK_OVERLAY_GRACE_MIN` are skipped and only logged as `DEFER` (UMTK just rewrote them; the sanitiser cron runs five minutes later), so the check no longer races the UMTK run
- **Maintenance**: Days since last `maintenance.sh` run
- **Re-alerts**: an unresolved issue is re-sent to Discord via `should_alert()` instead of only alerting on the first failure

#### Output

- Log: `logs/healthcheck/healthcheck_YYYYMMDD.log`
- Alert: Discord `notifications.error` webhook on service failure or high disk/temp
- Summary: `logs/` → `~/docker/piboard/data/healthcheck-summary.json` for the PiBoard health page

</details>

<details>
<summary><strong>piboard-data.sh</strong> — collect PiBoard status metrics</summary>

Collects system statistics, docker container status, service health, network metrics, and script last-run info every minute for the PiBoard dashboard.

Containers come from `services.docker_containers` and `systemctl --user` units (for example `piboard-api`) are
resolved by `LoadState`, so registering a service in `config.yml` is enough — nothing is hardcoded here.
Remote services are taken from `services.http_probes` with `origin=remote`.

#### Output

- Output JSON: `~/docker/piboard/data/system-status.json`
  - `services` — per-container/per-unit state, health and uptime
  - `disk_health` — SMART pass/fail, disk temperature, power-on hours, reallocated and pending sectors
  - `backup` — newest archive name, age, size, file count, `.last-backup.json` verdict and missing artifacts

</details>

<details>
<summary><strong>piboard-api.py</strong> — PiBoard action button API server</summary>

Python API backend running on port 5052 as a systemd user service (`piboard-api.service`). Proxied via PiBoard Nginx at `/api/actions/`. Listens for trigger requests from the PiBoard frontend dashboard to run scripts and execute homelab automation actions.

#### Endpoints

| Method | Route | Description |
|--------|-------|-------------|
| `GET` | `/api/actions/health` | Healthcheck and service status |
| `GET` | `/api/actions/jobs` | List recent background task jobs |
| `GET` | `/api/actions/jobs/{id}` | Poll status and log output of a specific job |
| `POST` | `/api/actions/run` | Trigger script execution (`{"task": "kometa" | "healthcheck" | "backup" | "audit" | ...}`) |
| `POST` | `/api/actions/aura/link` | 1-click MediUX Set Linker (`{"setId": "...", "ratingKey": "...", "title": "...", "mediaType": "movie"|"show"}`) |
| `POST` | `/api/actions/job/{id}/kill` | 1-Click Cancel / Terminate running background job (process group SIGTERM -> SIGKILL) |
| `POST` | `/api/actions/run/imagemaid-run` | Run ImageMaid image bloat cleanup & PhotoTranscoder cache prune |
| `POST` | `/api/actions/run/docker-prune` | Safe Docker prune (stopped containers, unused networks, dangling images) |

</details>

<details>
<summary><strong>maintenance.sh</strong> — system update & cleanup</summary>

Weekly system maintenance script. Runs package updates (including an explicit Plex Media Server upgrade), Docker updates and cleanup, log rotation, config/token validation, and sends a Discord summary.

#### What it does

1. System updates (`apt-get update && apt-get upgrade`, autoremove/autoclean, `journalctl --vacuum-time=3d`)
2. **Plex Media Server upgrade** (`apt-get install --only-upgrade plexmediaserver`) — see below
3. Docker container updates (pull + recreate on new images), then cleanup (`docker system prune`, `docker image prune`, container log truncation)
4. Config validation (YAML syntax check on every Kometa config/metadata/overlay file plus UMTK and scripts configs)
5. Plex token consistency check across Kometa, UMTK and ImageMaid
6. Disk maintenance (removes script/Kometa/UMTK logs past their retention, reports disk usage)
7. Sends summary notification to Discord

#### Why Plex is upgraded explicitly

`apt-get upgrade` alone is not enough for Plex:

- the package comes from `repo.plex.tv` (its own apt origin), and `unattended-upgrades` only allows
  Ubuntu `security`, so it never touches Plex;
- any release that bumps a library dependency is answered with **"kept back"** — the generic upgrade
  still returns success while the server silently stays on its install version (that is how the
  server sat on `1.41.4` while Plex advertised `1.43.6` for months).

`update_plex()` upgrades the package explicitly, logs the exact `from -> to` version, and then waits up
to 5 min for `$PLEX_URL/identity` to answer: a schema migration answers `503` while it runs, and
`systemctl is-active` would already report "active". Missing repo, failed upgrade, version mismatch and
an API that never returns are all reported to Discord as errors.

Requires the official repository:

```bash
deb [signed-by=/usr/share/keyrings/plexmediaserver.v2.gpg] https://repo.plex.tv/deb/ public main
```

#### Options

- `--scheduled` — Run mode for cron (Mondays 06:00): fully unattended, notifies Discord on success/failure
- `--update-plex` — Only refresh the package lists and upgrade Plex Media Server, then exit
- `--clean-docker` — Only prune Docker (images, volumes) and truncate container logs, then exit
- `--truncate-logs` — Only truncate Docker JSON logs >1 MB (natively rotated containers are skipped), then exit
- `--no-discord` — Skip Discord notifications
- No flags — Interactive menu (system updates, Docker, service restarts, disk maintenance, health/network checks, validation)

</details>

<details>
<summary><strong>backup.sh</strong> — configuration & database backup</summary>

Creates a zip archive of all critical configuration files **and both databases**, then verifies the
content before reporting success. Keeps the last 5 backups.

#### Folders backed up

- `~/kometa/config/` (plus `scripts/config.yml`)
- `~/UMTK/config/`
- `~/ImageMaid/config/`
- `~/docker/` (compose files + service configs, including PiBoard, Calendar Bot, and the `edge` ingress
  routing table `Caddyfile` — a bind mount, so no Docker volume backup can ever contain it)
- `~/.config/systemd/user/`
- Home Assistant / Matter / Thread configuration
- `crontab` and `AURA/aura.db`

#### Databases

- **AURA** — atomic SQLite online backup (`sqlite3 .backup`) of `aura.db`, safe while AURA runs
- **Floppy** — `pg_dump -Fc -Z6` executed *inside* the Floppy container against the private unix socket
  (`/run/floppy-pg`). PostgreSQL 18 has no TCP listener, so dumping over the network is impossible;
  copying `pgdata/` would capture torn pages. A dump smaller than 1 MB counts as a failure. Older
  installs still on SQLite fall back to the legacy `floppy.db` copy
- **NetBird** — `store.db` (peers, groups, policies, networks, setup keys) and `idp.db` (embedded-IdP
  accounts, password hash, MFA) are copied out of `netbird-server` with `docker cp` and validated with
  `PRAGMA quick_check`; `~/docker/netbird/config.yaml` rides along, because the DBs are unreadable
  without its `authSecret`/`encryptionKey`. The volume directory is root-only and the image ships no
  `sqlite3`, which is why the Docker API is used instead of the host binary

#### Verification

- `unzip -t` archive integrity
- **Content manifest** — the archive must contain the Kometa config, crontab, `aura.db` and the Floppy
  PostgreSQL dump; a valid ZIP with a missing database is still a failed backup. On hosts that run the
  NetBird control plane `docker/netbird/store.db` and `docker/netbird/idp.db` are required as well
- **Size drift** — a drop beyond `THRESH_BACKUP_SIZE_DRIFT_PCT` against the previous archive warns,
  because it usually means a collection directory silently stopped being captured

#### Output

- Archive: `/mnt/Media/backups/<hostname>-backup-YYYYMMDD.zip`
- Status: `/mnt/Media/backups/.last-backup.json` (read by `healthcheck.sh` and PiBoard)
- Log: `logs/backup/backup_YYYYMMDD_HHMMSS.log`

</details>

<details>
<summary><strong>archive-reports.sh</strong> — report archiving</summary>

Daily report archiving script. Checks for modified JSON/MD reports in `reports/` and archives date-stamped copies to `/mnt/Media/reports/`.

</details>

<details>
<summary><strong>fix-umtk-overlays.sh</strong> — UMTK overlay placeholder sanitiser</summary>

UMTK writes a comment-only `*_OVERLAYS.yml` when a category has no matching library items, and Kometa then refuses to load that file (`YAML Error: overlays attribute is required`). This script rewrites such placeholders (`overlays: {}`, `overlays: []`, bare `overlays:`, empty or comment-only files) with a valid overlay that matches nothing, so every overlay file referenced in `~/kometa/config/config.yml` loads cleanly and applies no artwork. UMTK overwrites the placeholder as soon as a show matches.

It also rewrites the `RequestNeeded` label filter that TSSK hardcodes into the New Show overlays (`label.not: Coming Soon, RequestNeeded`) and that UMTK writes into `UMTK_TV_NEW_SHOWS_OVERLAYS.yml` (bare `label.not: RequestNeeded`). The label only exists when UMTK's `label_request_needed` option is enabled; while it is disabled, Kometa aborts those overlays with `Plex Error: label: RequestNeeded not found`. Both forms are rewritten to `label.not: Coming Soon` — a label UMTK does maintain — so the overlay stays loadable and still excludes placeholder movies.

#### Schedule

| Time (UTC) | Trigger | Note |
|------------|---------|------|
| 01:05 and 15:05 | host cron `5 1 * * *` / `5 15 * * *` | five minutes after the UMTK container runs (01:00 / 15:00 UTC = 02:00 / 16:00 Berlin) |
| any | `healthcheck.sh` (every 30 min) | safety net for files older than `UMTK_OVERLAY_GRACE_MIN`; fresh UMTK files are logged as `DEFER` and left to the cron |

#### Config keys used

`tools.umtk_output` (default `~/UMTK/kometa`), `tools.umtk` (UMTK config dir, to read `label_request_needed`)

#### Output

- Log: `logs/fix-umtk-overlays/fix-umtk-overlays_YYYYMMDD_HHMMSS.log`

</details>

<details>
<summary><strong>library-catalog.sh</strong> — Plex library snapshot & diff</summary>

Generates a complete catalog of movies and TV shows in Plex. Diffs against the previous run to detect added or removed content.

#### Config keys used

`plex.url`, `plex.token`

#### Output

- Report: `reports/library-catalog.json` (overwritten each run)
- Baseline: `reports/library-catalog.baseline.json`

</details>

<details>
<summary><strong>metadata-audit.sh</strong> — Plex & AURA artwork audit</summary>

Audits artwork health across Plex and tracks AURA / MediUX poster and title card set coverage.

#### Checks performed

- **Plex Artwork**: Verifies poster/backdrop presence and TMDb/TVDb matching
- **AURA / MediUX Sets**: Tracks which movies and shows have active MediUX sets
- **Title Cards & Season Posters**: Detects TV shows with MediUX sets that lack episode title cards or season posters
- **Collection Posters**: Checks Plex Movie & TV collections for custom posters vs auto-generated collages
- **Orphaned AURA Sets**: Flags database entries for media removed from Plex
- **Missing Sets**: Generates direct clickable search links for unlinked movies/shows

#### Output

- Report: `reports/metadata-audit.json`

</details>

<details>
<summary><strong>encode-queue.sh</strong> — find re-encoding candidates</summary>

Scans for non-HEVC/non-AV1 files and generates a prioritized re-encode list sorted by size. Estimates space savings. Does NOT perform any encoding.

#### Config keys used

`media.*`

#### Output

- Report: `reports/encode-queue.json` (overwritten each run)

#### Usage

```bash
./encode-queue.sh                              # Both libraries, files >1GB
./encode-queue.sh "/mnt/Media/Movies"          # Movies only
./encode-queue.sh --min-size=2 --limit=20      # Only >2GB, top 20
```

</details>

<details>
<summary><strong>episode-gaps.sh</strong> — find TV shows with missing episodes</summary>

Compares Plex TV show episode counts against TMDB aired episodes. Reports shows where you have fewer episodes than have actually aired.

#### Config keys used

`plex.url`, `plex.token`, TMDb API key

#### Output

- Report: `reports/episode-gaps.json`

</details>

<details>
<summary><strong>storage-report.sh</strong> — disk usage by folder, codec, resolution</summary>

Scans media directories and generates a detailed storage report.

#### Output

- Report: `reports/storage-report.json`

</details>

<details>
<summary><strong>plex-vs-arrs.sh</strong> — compare Plex library against Radarr/Sonarr</summary>

Compares Plex library content against Radarr (movies) and Sonarr (TV shows) via their APIs. Finds items that exist in one system but not the other.

**UMTK placeholders are reported separately and never counted as mismatches** (`summary.total_mismatches` only covers real gaps):

- *movies* — the Plex file lives under an `/umtk/` placeholder folder (`data.movies.placeholders`) **and** Radarr tracks the movie without a file (`hasFile == false`). A Radarr movie whose file went missing while Plex serves it from the normal library still shows up as a mismatch.
- *shows* — Sonarr tracks the show (`tvdbId` match) but has not downloaded a single episode (`statistics.episodeFileCount == 0`, `data.shows.placeholders`). The bulk Plex listing exposes no show-level path, so Sonarr is the authority here.

#### Output

- Report: `reports/plex-vs-arrs.json` (`data.movies|shows.{plex_only,radarr_only|sonarr_only,placeholders,title_matches}`)

</details>

<details>
<summary><strong>media-analyzer.sh</strong> — filter/analyze video files</summary>

Scans video files, probes each for codec and resolution, filters by mode.

</details>

<details>
<summary><strong>runkometa.sh</strong> — interactive Kometa runner</summary>

Menu-driven interface for running [Kometa](https://github.com/Kometa-Team/Kometa) inside its Docker container with different options.

</details>

<details>
<summary><strong>import-plex-history-to-tautulli.py</strong> — backfill Tautulli history from Plex</summary>

Tautulli only records what it observes while running, so Plex-Wrapped (`pwft`,
`http://jarvis:2025`) shows days of data after a fresh install: on 2026-12-13
Tautulli held 5 sessions while Plex's own `metadata_item_views` log held 4451
views back to 2023-06-06. The script rebuilds the missing history rows from
that log.

- `metadata_items.id` *is* the Tautulli `rating_key`, so episodes keep their
  season/show keys and the wrapped artwork resolves through Tautulli's image
  proxy (`/library/metadata/<key>/thumb`).
- Platform, player and machine id come from Plex's `devices` table.
- Play time is estimated from the item runtime (`metadata_items.duration`,
  falling back to `media_items.duration`) — Plex stores no playback duration,
  IP address, bandwidth or transcode decision.
- Clusters of 3+ views in the same second are bulk "mark as watched" actions
  (one 280-episode cluster exists) and are skipped unless `--keep-bulk` is given.
- Accounts without a Tautulli user (a removed shared user) are skipped unless
  `--include-unmapped`; re-runs skip views already covered by a Tautulli
  session within `--duplicate-window` (3 h).

Tautulli pairs `session_history.id` with `session_history_metadata.id` and
`session_history_media_info.id`, so each imported view writes all three rows in
one transaction, after a dated `.bak-<timestamp>` copy:

```bash
sudo python3 ~/kometa/scripts/import-plex-history-to-tautulli.py                  # dry run
sudo python3 ~/kometa/scripts/import-plex-history-to-tautulli.py --since 2026-01-01
sudo docker stop tautulli
sudo python3 ~/kometa/scripts/import-plex-history-to-tautulli.py --since 2026-01-01 --apply
sudo docker start tautulli
curl -s -X POST http://localhost:2025/api/cache/sync \
     -H 'Content-Type: application/json' -d '{"full":true}'   # rebuild the pwft cache
```

Validated against a throwaway Tautulli container before the first real run:
`get_history` returned 447 records with correct `full_title`, `play_duration`,
`percent_complete: 100` and platform/player values.

</details>

---

## Crontab Setup

```cron
# Every 1 minute: PiBoard data collector
* * * * * /home/felix/kometa/scripts/piboard-data.sh

# Health check (every 30 minutes)
*/30 * * * * bash ~/kometa/scripts/healthcheck.sh

# Weekly config backup (Sundays 01:00)
0 1 * * 0 bash ~/kometa/scripts/backup.sh

# Library catalog (Sundays 01:30)
30 1 * * 0 bash ~/kometa/scripts/library-catalog.sh --quiet

# Metadata audit (Sundays 02:00)
0 2 * * 0 bash ~/kometa/scripts/metadata-audit.sh --quiet

# Episode gaps (Sundays 03:00)
0 3 * * 0 bash ~/kometa/scripts/episode-gaps.sh --quiet

# Scheduled maintenance, incl. Plex Media Server upgrade (Mondays 06:00)
0 6 * * 1 bash ~/kometa/scripts/maintenance.sh --scheduled

# Encode queue (1st of month 04:00)
0 4 1 * * bash ~/kometa/scripts/encode-queue.sh --quiet

# Storage report (28th of month 04:30)
30 4 28 * * bash ~/kometa/scripts/storage-report.sh --quiet

# Archive reports (daily 05:30)
30 5 * * * bash ~/kometa/scripts/archive-reports.sh --quiet

# Plex vs ARRs comparison (Sundays 02:30)
30 2 * * 0 bash ~/kometa/scripts/plex-vs-arrs.sh --quiet

# UMTK overlay sanitiser (5 min after each UMTK run: 02:00 / 16:00 Berlin)
5 1 * * * bash ~/kometa/scripts/fix-umtk-overlays.sh > /dev/null 2>&1
5 15 * * * bash ~/kometa/scripts/fix-umtk-overlays.sh > /dev/null 2>&1
```

The Docker-based services have their own internal schedules:

| Service | Schedule | Managed by |
|---------|----------|------------|
| Kometa | Daily at 05:00 | `KOMETA_TIMES` env var in compose |
| UMTK | Daily at 02:00 | Internal cron in container |
| AURA | AutoDownload daily at 04:00 | Internal cron in container |
| ImageMaid | Weekly Sundays at 07:00 | `SCHEDULE` in `.env` |

UMTK is also the generator for every TV collection Kometa ingests (`/umtk/*.yml` inside the Kometa
container): `Coming Soon`, `Upcoming Seasons`, `New Season Released`, `Upcoming Episode`,
`Upcoming Finale`, `Season Finale`, `Final Episode`, `Returning Shows`. It runs at 02:00,
before the 05:00 Kometa run, so the YAMLs are always fresh. `New Season Released`
(`recent_days_new_season_started: 91` in `~/UMTK/config/tssk_config.yml`; collection ratingKey `30482`)
lists shows whose newest season — season 2 or later — premiered within the last 91 days (Sonarr source,
monitored shows only, dated by the first downloaded episode's air date) and replaces the retired
`recently-premiered.sh` text-file list. That window is the only knob and the pool grows slowly — 91 of
the 222 Sonarr series have a single season (`31` d → 2 shows, `61` d → 4, `91` d → 6, `120` d → 10) — so
it was widened 31 → 61 → 91 days on 2026-12-11 to keep the row from being nearly empty.
Renamed from `New Season Started` on 2026-12-11: the title and
the `collection_name` in `tssk_config.yml` both changed, while the `NewSeasonStarted` label the TSSK
overlays key on stayed the same — and because Kometa matches collections by title, the rename has to be
done in Plex first (see `docs/kometa-plex-emoji-collection-removal-bug.md`).
TSSK `New Shows` (`+01_01_newshows`, 14-day *added* window) was
retired on 2026-12-02 — `build_collection: false` in `tssk_config.yml` and the Plex collection deleted —
because its window already overlapped `Older Shows Added`; the `RECENTLY ADDED` overlays are unaffected
(item-level `added: 14` filter, no label or collection dependency).

Those TSSK collections are set to `sync_mode: sync` (UMTK ships `append`, which only ever adds — it
never shrinks a shelf), so every window stays accurate: after the switch `Upcoming Seasons` dropped from
32 accumulated items to the 8 currently in its 61-day window, `Returning Shows` 89 → 78, and the stale
`New Shows` shelf (44 accumulated items, none inside the window) was deleted.

---

## Discord Notifications

All scripts share a single `discord_notify` function defined in `config.sh`. No per-script notification code needed.

---

## Configuration Reference

Everything `healthcheck.sh` and `piboard-data.sh` monitor comes from `config.yml` — no service names or
URLs are hardcoded in the scripts.

### `services.http_probes`

```yaml
services:
  http_probes:
    # name|url|codes|severity|gate|origin
    - plex|http://localhost:32400/identity|200,401|issue|container:plex|local
    - homeassistant|http://localhost:8123/|200,302|issue|container:homeassistant|local
    - adguardhome|http://192.168.178.59/|200,302|warning|always|remote
```

| Field | Values | Meaning |
|-------|--------|---------|
| `name` | free text | Label in logs, Discord alerts and PiBoard |
| `url` | URL | Probe target |
| `codes` | `200,401` | Accepted HTTP status codes (Plex answers 401 without a token) |
| `severity` | `issue` / `warning` | `issue` = failure (Discord + red card), `warning` = yellow only |
| `gate` | `container:<name>` / `always` | Skipped while that container is stopped, because the container check already reports it |
| `origin` | `local` / `remote` | `remote` probes never raise a hard failure, so an offline laptop cannot page you; they also feed the PiBoard remote-services card |

Probe a remote host by **LAN IP, never by mesh name**: `lumos` resolves only through NetBird
(`lumos.netbird.selfhosted`), so `http://lumos/` returned `000` for every one of the 10 NetBird
restart cycles on 2026-12-11 while AdGuard itself was up 4 days — a second alarm pointing at the
wrong service. Mesh reachability is what `netbird status` reports; the probe checks the service.

### `services.dns_resolver`

The LAN resolver (AdGuard Home on `lumos`) is probed on port 53, not just through its web UI:

```yaml
services:
  dns_resolver: 192.168.178.59        # empty = check skipped
  dns_test_name: piboard.felix-ho.de  # name only the rewrites answer
  dns_expect: 192.168.178.60          # empty = any A record accepted
```

A missing A record, or an A record that is not `dns_expect`, is reported as a warning. The second
condition catches the real-world degradation: a lost per-host rewrite is not an error, it falls
through the public `*` CNAME to the WAN IP, where Traefik answers `403`.

### Thresholds (`config.sh` defaults)

| Variable | Default | Meaning |
|----------|---------|---------|
| `THRESH_DISK_MEDIA_WARN` | `85` | Media drive usage (%) that triggers a warning, critical at `THRESH_DISK_MEDIA_CRITICAL` (95) |
| `THRESH_SMART_TEMP_WARN` | `55` | HDD/SSD temperature (°C) that triggers a warning |
| `THRESH_TASK_STALE_MIN` | `1560` | Minutes (~26 h) after which a scheduled task counts as "has not run" |
| `THRESH_BACKUP_MAX_AGE_DAYS` | `8` | Weekly backup + 1 day grace before it is stale |
| `THRESH_BACKUP_SIZE_DRIFT_PCT` | `40` | Shrink (%) versus the previous archive that is suspicious |
| `THRESH_PIBOARD_DATA_STALE_MIN` | `15` | Minutes after which `system-status.json` counts as stale |
| `THRESH_RENAG_HOURS` | `6` | Re-alert an unchanged, unresolved issue after N hours |

---

## File Structure

```
~/kometa/scripts/
├── config.yml              # Your config (gitignored, contains secrets)
├── config.yml.template     # Template with full documentation
├── config.sh               # Config loader + discord_notify function
├── healthcheck.sh
├── maintenance.sh
├── backup.sh
├── archive-reports.sh
├── runkometa.sh
├── library-catalog.sh
├── metadata-audit.sh
├── media-analyzer.sh
├── storage-report.sh
├── encode-queue.sh
├── episode-gaps.sh
├── plex-vs-arrs.sh         # Compare Plex vs Radarr/Sonarr
├── piboard-data.sh         # PiBoard system & service data collector
├── piboard-api.py          # PiBoard action API sidecar server
├── docs/                   # Known-issue / bug-report write-ups
│   ├── kometa-plex-emoji-collection-removal-bug.md
│   ├── plex-hub-order-collapse.md
│   └── plex-smart-filter-machine-id.md
├── logs/                   # Per-script log subdirectories (gitignored)
│   ├── archive-reports/
│   ├── backup/
│   ├── healthcheck/
│   ├── maintenance/
│   └── ...
├── encode-exclude.txt      # Encode queue exclusion patterns
└── reports/                # Generated JSON reports (gitignored)
```

---

## Known Issues

- **Home rows ignored `sort_title` after the Plex hub order collapsed** — Movies (section 4) had all
  20 custom hubs on the same numeric `hub_templates."order"` (`1000.00000000001` …
  `1000.00000000006`) because Plex bisects between neighbours on every move; once values tie, every
  further move is computed from a meaningless neighbour. Kometa logged `Hub Moved: …` for all 20 hubs
  while Home and *Manage Recommendations* kept a wrong order that survived re-runs, a Plex restart and
  hub re-promotion. TV (section 5) still had distinct values and sorted correctly — that asymmetry is
  the tell. **Fixed 2026-12-02** by blanking `settings.auto_sort_hubs` (Kometa chain-moves every hub on
  every full run, so a freshly renumbered band collapses again inside a single run) and renumbering
  `hub_templates."order"` to `1100 … 1775` (Movies) and `-16250 … 250` (TV) in `sort_title` order; later
  Kometa runs leave both bands untouched. The SQL recipe and verification queries live in
  [`docs/plex-hub-order-collapse.md`](docs/plex-hub-order-collapse.md) — re-run it after changing any
  collection `sort_title`.

- **`Continue Watching` was the last row of the TV library** — the TV band from the fix above was
  *negative* (`-16250 … 250`) while Plex sorts custom hubs by `hub_templates."order"` ascending and puts
  its built-in `Continue Watching` row at `1000`. Every TV collection therefore sorted above
  in-progress episodes, leaving the most-used row at the bottom (Movies was fine: its band sat at
  `1100 … 1775`, above `1000`). Two new collections had also landed at `10000` / `11000`, i.e. after
  every built-in row. **Fixed 2026-12-11** by renumbering *both* sections into `1100 … 1900` (22/22
  distinct hubs each) with Plex stopped and the library DB backed up; `Continue Watching` is now row 1
  in both libraries. Plex appends new hubs outside the band, so re-run the recipe whenever collections
  are added, not only when `sort_title`s change. Three collections added on 2026-12-11 (*Family Night*,
  *Comfort Rewatch*, *British TV*) landed at `10000` / `11000` exactly as predicted; the repair is now
  scripted in [`plex-hub-renumber.py`](plex-hub-renumber.py), which re-spaced the bands to
  `1040 … 1960` (24 Movies hubs) and `1041.667 … 1958.333` (23 TV hubs).

- **Kometa could not remove items from emoji-named Plex collections** — Plex `1.41.4.9463`, Kometa
  `nightly`. Runs logged `N Movie Removed` / `N Show Removed`, but Plex kept the items, so collections
  such as `Most Watched This Week` accumulated stale members (including `Coming Soon` leaks). plexapi
  sends emoji as 4-byte UTF-8 in the `collection[].tag.tag-=` remove parameter; Plex only matches
  CESU-8. Adds are unaffected (index-form rewrite).

  **Mitigated 2026-11-24** — every collection name is now ASCII-only (no emoji in `config/movies.yml`,
  `config/tv.yml`, `~/UMTK/config/config.yml` or `~/UMTK/config/tssk_config.yml`) and the existing Plex
  collections were renamed in place, so their ratingKeys (and AURA artwork mappings) survived. Verified
  with a collections-only Kometa run: Movies `Most Watched This Week` 37 → 22 items, TV 44 → 30.
  Keep new collection names emoji-free; accented letters (`Español`, `Deutsch`) are fine — only
  astral-plane emoji break the tag match. Evidence, repro and probes:
  [`docs/kometa-plex-emoji-collection-removal-bug.md`](docs/kometa-plex-emoji-collection-removal-bug.md).

- **Smart collections were empty after Plex regenerated its `machineIdentifier`** — *New Movies*,
  *Older Movies Added*, *What Should I Watch?*, *Late Night*, *Weekend Blockbusters*, *Date Night*,
  *Easy Watching*, *In the Feels* and eight TV collections vanished from Plex Home although they were
  promoted, ordered and unchanged in Kometa; the library grid still showed a count but the collection
  listed nothing. A smart filter is stored as one absolute
  `server://<machineIdentifier>/com.plexapp.plugins.library/…` URI, and the id changed on 2026-11-22,
  so every filter untouched since then pointed at a server that no longer exists — the cached
  `childCount` stayed healthy, `…/children` returned 0 and `/hubs` reported `size=0`, so the client
  rendered no row at all. **Fixed 2026-12-12** by rewriting the URIs through Kometa's own update path
  (`PUT /library/collections/<ratingKey>/items?uri=…`, plus the `PUT /playlists/…` variant for smart
  playlists) and restarting Plex so the cached Home hubs rebuilt. The nightly Kometa run cannot heal
  this — it compares only the query part of the filter, which was still correct. Script, diagnosis and
  verification queries: [`plex-smart-filter-repair.py`](plex-smart-filter-repair.py),
  [`docs/plex-smart-filter-machine-id.md`](docs/plex-smart-filter-machine-id.md).

---

## Related Projects

- [Kometa](https://github.com/Kometa-Team/Kometa) — Metadata, collections, and overlays for Plex
- [UMTK](https://github.com/netplexflix/Upcoming-Movies-TV-Shows-for-Kometa) — Upcoming movies/TV shows + status overlays
- [Floppy](https://github.com/dannyvfilms/Floppy) — Self-hosted media tracker
- [Simkl](https://simkl.com/) — External media tracker (cloud, syncs via Plex webhook)
- [ImageMaid](https://github.com/Kometa-Team/ImageMaid) — Plex image cleanup and DB optimization
- [AURA](https://github.com/mediux-team/AURA) — Artwork management via [MediUX](https://mediux.pro/)