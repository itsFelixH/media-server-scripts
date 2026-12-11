#!/usr/bin/env python3
"""Renumber the Plex custom collection hubs into the band between the built-in rows.

Plex keeps the Home-row order in ``hub_templates."order"`` (a float). Built-in rows sit on
1000 (Continue Watching / On Deck), 2000, 3000, ..., while every newly created collection hub
is appended at 10000+ - below all built-ins, so a fresh collection shows up at the bottom of
the Home shelf. This tool re-spaces all ``custom.collection.*`` hubs of a library evenly inside
1000 ... 2000, keeping the sequence encoded in the collection ``sort_title`` (+01_01 ... +08_99).

Usage (this repo does not track exec bits, so call it through python3):
    sudo python3 plex-hub-renumber.py                  # dry run, prints the plan only
    sudo python3 plex-hub-renumber.py --apply          # stop Plex, back up the DB, renumber, start Plex
    sudo python3 plex-hub-renumber.py --apply --sections 4

The Plex token comes from ``$PLEX_TOKEN`` or ``plex.token`` in the Kometa config, so no secret is
kept in this file. Background and pitfalls: docs/plex-hub-order-collapse.md.
"""

from __future__ import annotations

import argparse
import json
import os
import sqlite3
import subprocess
import sys
import time
import urllib.request
from dataclasses import dataclass
from pathlib import Path

KOMETA_CONFIG = Path("/home/felix/kometa/config/config.yml")
DEFAULT_URL = "http://localhost:32400"
DEFAULT_DB = Path(
    "/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/"
    "Plug-in Support/Databases/com.plexapp.plugins.library.db"
)
BACKUP_DIR = Path("/home/felix/plex-db-backups")
SERVICE = "plexmediaserver"
BAND_START = 1000.0
BAND_END = 2000.0
DEFAULT_SECTIONS = (4, 5)
HUB_PREFIX = "custom.collection."


@dataclass(frozen=True)
class Hub:
    """One custom collection hub and the order value it should end up with."""

    hub_id: int
    rating_key: int
    title: str
    sort_title: str
    old_order: float
    new_order: float


def plex_credentials() -> tuple[str, str]:
    """Return (url, token) from the environment, falling back to the Kometa config."""
    url = os.environ.get("PLEX_URL", "")
    token = os.environ.get("PLEX_TOKEN", "")
    if not (url and token) and KOMETA_CONFIG.is_file():
        in_plex = False
        for line in KOMETA_CONFIG.read_text(encoding="utf-8").splitlines():
            stripped = line.strip()
            if stripped.startswith("plex:"):
                in_plex = True
                continue
            if in_plex and line[:1] not in (" ", "\t"):
                in_plex = False
            if not in_plex:
                continue
            if stripped.startswith("url:"):
                url = url or stripped.split(":", 1)[1].strip().strip("'\"")
            elif stripped.startswith("token:"):
                token = token or stripped.split(":", 1)[1].strip().strip("'\"")
    if not token:
        sys.exit(f"No Plex token: set PLEX_TOKEN or plex.token in {KOMETA_CONFIG}")
    # Kometa's own config talks to Plex through the Docker bridge; on the host it is localhost.
    return (url or DEFAULT_URL).rstrip("/").replace("//host.docker.internal:", "//localhost:"), token


def api(url: str, token: str, path: str) -> dict:
    request = urllib.request.Request(
        url + path, headers={"Accept": "application/json", "X-Plex-Token": token}
    )
    with urllib.request.urlopen(request, timeout=120) as response:
        return json.load(response)["MediaContainer"]


def collection_titles(url: str, token: str, section: int) -> dict[int, tuple[str, str]]:
    """ratingKey -> (title, titleSort) for every collection in a section."""
    titles: dict[int, tuple[str, str]] = {}
    for item in api(url, token, f"/library/sections/{section}/collections").get("Metadata", []):
        titles[int(item["ratingKey"])] = (
            item.get("title", "?"),
            item.get("titleSort") or item.get("title", "?"),
        )
    return titles


def build_plan(db: Path, url: str, token: str, sections: tuple[int, ...]) -> list[Hub]:
    """Return every custom hub of the requested sections with its target order value."""
    connection = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    plan: list[Hub] = []
    try:
        for section in sections:
            titles = collection_titles(url, token, section)
            rows = connection.execute(
                'SELECT id, identifier, "order" FROM hub_templates '
                "WHERE section = ? AND identifier LIKE ?",
                (section, f"{HUB_PREFIX}{section}.%"),
            ).fetchall()
            entries = []
            for hub_id, identifier, old_order in rows:
                rating_key = int(identifier.split(".")[-1])
                title, sort_title = titles.get(rating_key, (f"<{rating_key} missing>", "zzzz"))
                entries.append(
                    (sort_title.lower(), old_order, hub_id, rating_key, title, sort_title)
                )
            entries.sort(key=lambda entry: (entry[0], entry[1]))
            count = len(entries)
            for index, (_key, old_order, hub_id, rating_key, title, sort_title) in enumerate(entries):
                plan.append(
                    Hub(
                        hub_id=hub_id,
                        rating_key=rating_key,
                        title=title,
                        sort_title=sort_title,
                        old_order=old_order,
                        new_order=BAND_START + (BAND_END - BAND_START) * (index + 1) / (count + 1),
                    )
                )
    finally:
        connection.close()
    return plan


def print_plan(plan: list[Hub]) -> None:
    print(f"{'old':>9}  {'new':>8}  {'sort_title':<28} {'title':<28} ratingKey")
    for hub in plan:
        appended = "  (new: outside band)" if hub.old_order >= BAND_END else ""
        print(
            f"{hub.old_order:9.3f}  {hub.new_order:8.3f}  {hub.sort_title:<28} "
            f"{hub.title:<28} {hub.rating_key}{appended}"
        )


def apply_plan(db: Path, plan: list[Hub]) -> None:
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    backup = BACKUP_DIR / f"library_{time.strftime('%Y%m%d_%H%M%S')}.db"

    subprocess.run(["systemctl", "stop", SERVICE], check=True)
    try:
        source = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
        target = sqlite3.connect(backup)
        try:
            source.backup(target)
        finally:
            target.close()
            source.close()
        print(f"backup written: {backup}")

        connection = sqlite3.connect(db)
        try:
            with connection:
                for hub in plan:
                    connection.execute(
                        'UPDATE hub_templates SET "order" = ? WHERE id = ?',
                        (hub.new_order, hub.hub_id),
                    )
        finally:
            connection.close()
        print(f"renumbered {len(plan)} custom hubs")
    finally:
        subprocess.run(["systemctl", "start", SERVICE], check=True)


def wait_for_plex(url: str, token: str) -> None:
    for _ in range(60):
        time.sleep(2)
        try:
            api(url, token, "/library/sections")
            print("Plex is back up")
            return
        except Exception:  # noqa: BLE001 - poll until the API answers again
            continue
    print("warning: Plex API did not answer within 120 s", file=sys.stderr)


def report_ties(db: Path, sections: tuple[int, ...]) -> None:
    """Print hubs vs distinct order values per section; ties mean the repair did not take."""
    connection = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        for section in sections:
            hubs, distinct, low, high = connection.execute(
                'SELECT COUNT(*), COUNT(DISTINCT "order"), MIN("order"), MAX("order") '
                "FROM hub_templates WHERE section = ? AND identifier LIKE ?",
                (section, f"{HUB_PREFIX}{section}.%"),
            ).fetchone()
            status = "ok" if hubs == distinct else "TIES!"
            print(
                f"section {section}: {hubs} hubs, {distinct} distinct values "
                f"({low:.3f} ... {high:.3f}) {status}"
            )
    finally:
        connection.close()


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--apply", action="store_true", help="stop Plex, renumber, start Plex")
    parser.add_argument("--db", type=Path, default=DEFAULT_DB, help="library database path")
    parser.add_argument(
        "--sections",
        type=int,
        nargs="+",
        default=list(DEFAULT_SECTIONS),
        help="library section keys to renumber (default: 4 5)",
    )
    args = parser.parse_args()

    if not args.db.is_file():
        sys.exit(f"library database not found: {args.db}")
    if args.apply and os.geteuid() != 0:
        sys.exit("--apply needs root: re-run with sudo")

    url, token = plex_credentials()
    sections = tuple(args.sections)
    plan = build_plan(args.db, url, token, sections)
    print_plan(plan)

    if not args.apply:
        print("\nDRY RUN - nothing written. Re-run with --apply.")
        return 0

    apply_plan(args.db, plan)
    wait_for_plex(url, token)
    report_ties(args.db, sections)
    return 0


if __name__ == "__main__":
    sys.exit(main())
