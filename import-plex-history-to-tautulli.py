#!/usr/bin/env python3
"""Backfill Tautulli's watch history from Plex's own view log.

Tautulli only knows what it observed while running: a fresh install starts with
an almost empty history (jarvis: 5 sessions, first on 2026-12-08), so
Plex-Wrapped shows days instead of a year. Plex keeps its own per-account view
log in ``metadata_item_views`` (jarvis: 4451 views back to 2023-06-06) with the
account, the item guid, the device and the exact view timestamp - enough to
rebuild the history rows Tautulli would have written.

What is recovered, and what is estimated:

* ``rating_key`` - Plex ``metadata_items.id`` *is* the Tautulli rating key, so
  episodes keep their season/show keys and Plex-Wrapped artwork (which builds
  ``/library/metadata/<key>/thumb`` paths) resolves through the image proxy.
* ``platform`` / ``player`` / ``machine_id`` - from Plex's ``devices`` table via
  ``metadata_item_views.device_id``; the client product is not stored, so it
  stays NULL.
* play time - estimated from the item runtime (``metadata_items.duration``).
  Plex records a view only once an item counts as watched, so runtime is the
  closest available approximation; the real play duration is not stored.
* not recoverable - IP address, bandwidth, paused time, transcode decisions.

Bulk "mark as watched" actions write many rows with the *identical* second (one
280-episode cluster here). Every cluster of ``--bulk-threshold`` (3) or more
views per account and second is skipped unless ``--keep-bulk`` is given,
because those marks never corresponded to playback.

Tautulli pairs its tables 1:1 (``session_history.id ==
session_history_metadata.id``, plus a ``session_history_media_info`` row of the
same id), so every imported view writes all three. The Tautulli database is
written directly, which needs the container stopped; a running container is
refused without ``--force``. A dated ``.bak-<timestamp>`` copy is taken before
the first write, and re-running is safe: a view whose user and rating key
already have a session within ``--duplicate-window`` seconds is skipped.

Usage (dry run is the default, exactly like ``plex-smart-filter-repair.py``):

    python3 import-plex-history-to-tautulli.py                      # preview everything
    python3 import-plex-history-to-tautulli.py --since 2026-01-01    # preview the wrapped year
    sudo docker stop tautulli
    sudo python3 import-plex-history-to-tautulli.py --since 2026-01-01 --apply
    sudo docker start tautulli
    curl -s -X POST http://localhost:2025/api/cache/sync \\
         -H 'Content-Type: application/json' -d '{"full":true}'      # rebuild the pwft cache
"""

from __future__ import annotations

import argparse
import datetime as dt
import shutil
import sqlite3
import subprocess
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

PLEX_DB = Path(
    "/var/lib/plexmediaserver/Library/Application Support/Plex Media Server"
    "/Plug-in Support/Databases/com.plexapp.plugins.library.db"
)
TAUTULLI_DB = Path("/home/felix/docker/tautulli/config/tautulli.db")
TAUTULLI_CONTAINER = "tautulli"

MEDIA_TYPES = {1: "movie", 4: "episode"}
DEFAULT_BULK_THRESHOLD = 3
DEFAULT_DUPLICATE_WINDOW = 3 * 3600
VIEW_QUERY = """
SELECT v.id, v.account_id, v.viewed_at,
       m.id AS item_id, m.metadata_type, m.title, m."index" AS item_index,
       m."year", COALESCE(m.duration,
           (SELECT MAX(duration) FROM media_items WHERE metadata_item_id = m.id))
           AS duration,
       m.library_section_id, m.guid, m.content_rating,
       m.summary, m.rating, m.original_title, m.updated_at AS item_updated_at,
       s.id AS season_id, s.title AS season_title, s."index" AS season_index,
       s.updated_at AS season_updated_at,
       sh.id AS show_id, sh.title AS show_title,
       sh.updated_at AS show_updated_at,
       d.platform, d.name AS device_name, d.identifier AS machine_id
FROM metadata_item_views v
JOIN metadata_items m ON m.guid = v.guid AND m.metadata_type = v.metadata_type
LEFT JOIN metadata_items s ON s.id = m.parent_id
LEFT JOIN metadata_items sh ON sh.id = s.parent_id
LEFT JOIN devices d ON d.id = v.device_id
WHERE v.viewed_at >= ? AND v.viewed_at < ?
ORDER BY v.viewed_at
"""

SH_INSERT = """
INSERT INTO session_history (
    id, reference_id, started, stopped, rating_key, user_id, user, ip_address,
    paused_counter, player, product, product_version, platform,
    platform_version, profile, machine_id, bandwidth, location,
    quality_profile, secure, relayed, parent_rating_key,
    grandparent_rating_key, media_type, section_id, live, transcode_decision,
    view_offset
) VALUES (
    ?, ?, ?, ?, ?, ?, ?, NULL, 0, ?, NULL, NULL, ?, NULL, NULL, ?, NULL,
    NULL, NULL, NULL, NULL, ?, ?, ?, ?, 0, NULL, ?
)
"""

SHM_INSERT = """
INSERT INTO session_history_metadata (
    id, rating_key, parent_rating_key, grandparent_rating_key, title,
    parent_title, grandparent_title, original_title, full_title, media_index,
    parent_media_index, thumb, parent_thumb, grandparent_thumb, art, media_type,
    year, last_viewed_at, content_rating, summary, rating, duration, guid, live
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
"""

# A matching media-info row keeps imported sessions in Tautulli's searched
# history, whose join on that table is an inner one. Stream details are unknown.
SHMI_INSERT = """
INSERT INTO session_history_media_info (id, rating_key, duration)
VALUES (?, ?, ?)
"""


@dataclass(frozen=True)
class Account:
    """A Plex account resolved to a Tautulli user."""

    plex_id: int
    plex_name: str
    user_id: int
    user_name: str
    mapped: bool


@dataclass(frozen=True)
class View:
    """One Plex view record joined with its item hierarchy and device."""

    view_id: int
    account_id: int
    viewed_at: int
    item_id: int
    media_type: str
    title: str
    item_index: int | None
    year: int | None
    duration_ms: int
    section_id: int
    guid: str
    content_rating: str | None
    summary: str | None
    rating: float | None
    original_title: str | None
    season_id: int | None
    season_title: str | None
    season_index: int | None
    show_id: int | None
    show_title: str | None
    thumb: str | None
    parent_thumb: str | None
    grandparent_thumb: str | None
    art: str | None
    platform: str | None
    player: str | None
    machine_id: str | None

    @property
    def full_title(self) -> str:
        if self.media_type == "episode" and self.show_title:
            return f"{self.show_title} - {self.title}"
        return self.title


def thumb_path(item_id: int | None, updated_at: int | None, kind: str) -> str | None:
    """Rebuild the Plex image path Tautulli stores, e.g. /library/metadata/12/thumb/779."""
    if not item_id:
        return None
    if not updated_at:
        return f"/library/metadata/{item_id}/{kind}"
    return f"/library/metadata/{item_id}/{kind}/{updated_at}"
def connect_readonly(path: Path) -> sqlite3.Connection:
    """Open a SQLite database without taking locks or writing journals."""
    if not path.exists():
        raise SystemExit(f"database not found: {path}")
    conn = sqlite3.connect(f"file:{path.as_posix()}?immutable=1", uri=True, timeout=30)
    conn.row_factory = sqlite3.Row
    return conn


def load_accounts(plex: sqlite3.Connection, tautulli: sqlite3.Connection) -> dict[int, Account]:
    """Map every Plex account id to a Tautulli user.

    Plex stores the server owner under the local account id 1, Tautulli under the
    plex.tv id (3225091 here), so ids only agree for shared users - the name is
    the reliable key. Unmatched accounts keep their own id and are reported
    (and skipped unless ``--include-unmapped``).
    """
    users = {
        row["user_id"]: row["username"] or row["friendly_name"] or f"user {row['user_id']}"
        for row in tautulli.execute("SELECT user_id, username, friendly_name FROM users")
    }
    by_name = {name.casefold(): user_id for user_id, name in users.items()}

    accounts: dict[int, Account] = {}
    for row in plex.execute("SELECT id, name FROM accounts"):
        plex_id, plex_name = row["id"], row["name"] or ""
        if plex_id in users:
            accounts[plex_id] = Account(plex_id, plex_name, plex_id, users[plex_id], True)
        elif plex_name.casefold() in by_name:
            user_id = by_name[plex_name.casefold()]
            accounts[plex_id] = Account(plex_id, plex_name, user_id, users[user_id], True)
        elif plex_id == 0:
            accounts[plex_id] = Account(plex_id, plex_name, 0, "Local", True)
        else:
            accounts[plex_id] = Account(plex_id, plex_name, plex_id, plex_name, False)
    return accounts


def fetch_views(plex: sqlite3.Connection, since: int, until: int) -> list[View]:
    """Read every view in the window whose item still exists in the library."""
    views: list[View] = []
    for row in plex.execute(VIEW_QUERY, (since, until)):
        media_type = MEDIA_TYPES.get(row["metadata_type"])
        if media_type is None:
            continue
        movie = media_type == "movie"
        item_id = row["item_id"]
        season_id = None if movie else row["season_id"]
        show_id = None if movie else row["show_id"]
        views.append(
            View(
                view_id=row["id"],
                account_id=row["account_id"],
                viewed_at=row["viewed_at"],
                item_id=item_id,
                media_type=media_type,
                title=row["title"] or "",
                item_index=row["item_index"],
                year=row["year"],
                duration_ms=row["duration"] or 0,
                section_id=row["library_section_id"],
                guid=row["guid"] or "",
                content_rating=row["content_rating"],
                summary=row["summary"],
                rating=row["rating"],
                original_title=row["original_title"],
                season_id=season_id,
                season_title=None if movie else row["season_title"],
                season_index=None if movie else row["season_index"],
                show_id=show_id,
                show_title=None if movie else row["show_title"],
                thumb=thumb_path(item_id, row["item_updated_at"], "thumb"),
                parent_thumb=thumb_path(season_id, row["season_updated_at"], "thumb"),
                grandparent_thumb=thumb_path(show_id, row["show_updated_at"], "thumb"),
                art=thumb_path(item_id, row["item_updated_at"], "art"),
                platform=row["platform"] or None,
                player=row["device_name"] or None,
                machine_id=row["machine_id"] or None,
            )
        )
    return views


def existing_sessions(tautulli: sqlite3.Connection) -> dict[tuple[int, int], list[int]]:
    """Index Tautulli's own sessions by (user_id, rating_key) for duplicate checks."""
    index: dict[tuple[int, int], list[int]] = {}
    for row in tautulli.execute("SELECT user_id, rating_key, started FROM session_history"):
        index.setdefault((row["user_id"], row["rating_key"]), []).append(row["started"] or 0)
    return index
def plan_import(
    views: list[View],
    accounts: dict[int, Account],
    sessions: dict[tuple[int, int], list[int]],
    bulk_threshold: int,
    keep_bulk: bool,
    include_unmapped: bool,
    duplicate_window: int,
) -> tuple[list[tuple[View, Account]], Counter]:
    """Split the view log into import rows and skip reasons."""
    stats: Counter = Counter()
    clusters = Counter((view.account_id, view.viewed_at) for view in views)
    planned: list[tuple[View, Account]] = []

    for view in views:
        stats["views"] += 1
        account = accounts.get(view.account_id)
        if account is None:
            stats["skipped_unknown_account"] += 1
            continue
        if not account.mapped and not include_unmapped:
            stats["skipped_unmapped"] += 1
            continue
        if not keep_bulk and clusters[(view.account_id, view.viewed_at)] >= bulk_threshold:
            stats["skipped_bulk"] += 1
            continue
        if view.duration_ms <= 0:
            stats["warn_zero_duration"] += 1
        if view.media_type == "episode" and not (view.season_id and view.show_id):
            stats["skipped_orphan_episode"] += 1
            continue
        if any(
            abs(started - view.viewed_at) <= duplicate_window
            for started in sessions.get((account.user_id, view.item_id), ())
        ):
            stats["skipped_duplicate"] += 1
            continue
        planned.append((view, account))
    return planned, stats


def describe(
    planned: list[tuple[View, Account]],
    stats: Counter,
    since: int,
    until: int,
    unreadable: int = 0,
) -> None:
    """Print the import plan grouped by year, plus every skip reason."""
    start = dt.datetime.fromtimestamp(since) if since else None
    end = dt.datetime.fromtimestamp(until) if until < 2**31 else None
    if start and end:
        window = f"{start:%Y-%m-%d} .. {end:%Y-%m-%d}"
    elif start:
        window = f"{start:%Y-%m-%d} .. now"
    elif end:
        window = f"up to {end:%Y-%m-%d}"
    else:
        window = "all records"
    print(f"Plex view log window: {window}")
    print(f"Views considered:     {stats['views']}")
    print(f"Rows to import:       {len(planned)}")

    ordered = sorted(planned, key=lambda pair: pair[0].viewed_at)
    for year in sorted({dt.datetime.fromtimestamp(v.viewed_at).year for v, _ in ordered}):
        rows = [(v, a) for v, a in ordered if dt.datetime.fromtimestamp(v.viewed_at).year == year]
        hours = sum(view.duration_ms for view, _ in rows) / 3_600_000
        per_user = Counter(account.user_name for _, account in rows)
        users = ", ".join(f"{name} {count}" for name, count in per_user.most_common())
        print(f"  {year}: {len(rows):5d} rows, {hours:8.1f} h   {users}")

    print("Skipped:")
    print(f"  bulk marks (clusters of {DEFAULT_BULK_THRESHOLD}+ in one second): "
          f"{stats['skipped_bulk']}")
    print(f"  already recorded by Tautulli:       {stats['skipped_duplicate']}")
    print(f"  accounts without a Tautulli user:   {stats['skipped_unmapped']}")
    print(f"  items no longer in the library:     {unreadable}")
    if stats["skipped_orphan_episode"]:
        print(f"  episodes without season/show:       {stats['skipped_orphan_episode']}")
    if stats["skipped_unknown_account"]:
        print(f"  unknown accounts:                   {stats['skipped_unknown_account']}")
    if stats["warn_zero_duration"]:
        print(f"  warnings: {stats['warn_zero_duration']} views have no runtime (imported as 0 s)")


def container_running() -> bool:
    """True when the Tautulli container is up (writing its database then is unsafe)."""
    try:
        result = subprocess.run(
            ["docker", "inspect", "-f", "{{.State.Running}}", TAUTULLI_CONTAINER],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"warning: docker query failed ({exc}); assuming stopped", file=sys.stderr)
        return False
    return result.stdout.strip() == "true"


def backup(path: Path) -> Path:
    """Copy the database (and any WAL sidecars) next to the original."""
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    target = path.with_name(f"{path.name}.bak-{stamp}")
    shutil.copy2(path, target)
    for suffix in ("-wal", "-shm"):
        sidecar = path.with_name(path.name + suffix)
        if sidecar.exists():
            shutil.copy2(sidecar, target.with_name(target.name + suffix))
    return target
def apply_import(planned: list[tuple[View, Account]], db_path: Path) -> int:
    """Insert every planned view into Tautulli's three history tables."""
    conn = sqlite3.connect(db_path, timeout=60)
    try:
        next_id = conn.execute("SELECT COALESCE(MAX(id), 0) FROM session_history").fetchone()[0]
        with conn:
            for view, account in planned:
                next_id += 1  # explicit ids keep session_history and metadata aligned
                duration_s = view.duration_ms // 1000
                stopped = view.viewed_at + (duration_s if duration_s > 0 else 1)
                conn.execute(
                    SH_INSERT,
                    (
                        next_id,
                        next_id,
                        view.viewed_at,
                        stopped,
                        view.item_id,
                        account.user_id,
                        account.user_name,
                        view.player,
                        view.platform,
                        view.machine_id,
                        view.season_id,
                        view.show_id,
                        view.media_type,
                        view.section_id,
                        view.duration_ms,
                    ),
                )
                conn.execute(
                    SHM_INSERT,
                    (
                        next_id,
                        view.item_id,
                        view.season_id,
                        view.show_id,
                        view.title,
                        view.season_title,
                        view.show_title,
                        view.original_title or "",
                        view.full_title,
                        view.item_index,
                        view.season_index,
                        view.thumb,
                        view.parent_thumb,
                        view.grandparent_thumb,
                        view.art,
                        view.media_type,
                        view.year,
                        view.viewed_at,
                        view.content_rating,
                        view.summary,
                        view.rating,
                        view.duration_ms,
                        view.guid,
                    ),
                )
                conn.execute(SHMI_INSERT, (next_id, view.item_id, view.duration_ms))
    finally:
        conn.close()
    return len(planned)


def parse_date(value: str) -> int:
    """Parse YYYY-MM-DD into an epoch second (local midnight)."""
    try:
        return int(dt.datetime.strptime(value, "%Y-%m-%d").timestamp())
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"expected YYYY-MM-DD, got {value!r}") from exc
def build_parser() -> argparse.ArgumentParser:
    """Command line options (dry run unless --apply)."""
    parser = argparse.ArgumentParser(
        description="Backfill Tautulli history from Plex's metadata_item_views log.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument("--apply", action="store_true", help="write to the Tautulli database")
    parser.add_argument("--since", type=parse_date, help="only views on/after this date")
    parser.add_argument("--until", type=parse_date, help="only views before this date")
    parser.add_argument(
        "--bulk-threshold",
        type=int,
        default=DEFAULT_BULK_THRESHOLD,
        help="views per account and identical second that count as a bulk mark",
    )
    parser.add_argument("--keep-bulk", action="store_true", help="import bulk marks as well")
    parser.add_argument(
        "--include-unmapped",
        action="store_true",
        help="import accounts that have no Tautulli user",
    )
    parser.add_argument(
        "--duplicate-window",
        type=int,
        default=DEFAULT_DUPLICATE_WINDOW,
        help="seconds around a Tautulli session that mark a view as duplicate",
    )
    parser.add_argument("--force", action="store_true", help="write even if the container runs")
    parser.add_argument("--plex-db", type=Path, default=PLEX_DB)
    parser.add_argument("--tautulli-db", type=Path, default=TAUTULLI_DB)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()

    since = args.since if args.since is not None else 0
    until = args.until if args.until is not None else 2**31
    if until <= since:
        parser.error("--until must be after --since")

    plex = connect_readonly(args.plex_db)
    tautulli = connect_readonly(args.tautulli_db)
    accounts = load_accounts(plex, tautulli)
    total_views = plex.execute(
        "SELECT COUNT(*) FROM metadata_item_views WHERE viewed_at >= ? AND viewed_at < ?",
        (since, until),
    ).fetchone()[0]
    views = fetch_views(plex, since, until)
    planned, stats = plan_import(
        views,
        accounts,
        existing_sessions(tautulli),
        args.bulk_threshold,
        args.keep_bulk,
        args.include_unmapped,
        args.duplicate_window,
    )
    tautulli.close()
    plex.close()

    print("Account mapping (Plex id -> Tautulli user):")
    for account in accounts.values():
        flag = "" if account.mapped else "  [no Tautulli user]"
        name = account.plex_name or "(unnamed)"
        print(f"  {account.plex_id:>10} {name:<20} -> {account.user_id} "
              f"{account.user_name}{flag}")
    unmatched = total_views - len(views)
    describe(planned, stats, since, until, unreadable=unmatched)

    if not args.apply:
        print("\nDry run - nothing written. Re-run with --apply (container stopped) to import.")
        return 0
    if not planned:
        print("\nNothing to import.")
        return 0
    if container_running() and not args.force:
        print(
            f"\n{TAUTULLI_CONTAINER} is running; writing its database now can corrupt it.\n"
            f"  sudo docker stop {TAUTULLI_CONTAINER}  ->  re-run  ->  "
            f"sudo docker start {TAUTULLI_CONTAINER}",
            file=sys.stderr,
        )
        return 2

    saved = backup(args.tautulli_db)
    print(f"\nBackup written: {saved}")
    inserted = apply_import(planned, args.tautulli_db)
    print(f"Inserted {inserted} history rows.")
    print(
        f"Next: sudo docker start {TAUTULLI_CONTAINER}, then rebuild the Plex-Wrapped cache:\n"
        "  curl -s -X POST http://localhost:2025/api/cache/sync "
        "-H 'Content-Type: application/json' -d '{\"full\":true}'"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
