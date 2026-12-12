#!/usr/bin/env python3
"""Repair smart collections whose stored filter URI points at a stale Plex server id.

Plex stores a smart collection's filter as an absolute URI:

    server://<machineIdentifier>/com.plexapp.plugins.library/library/sections/4/all?type=1&...

Plex resolves that URI only while <machineIdentifier> matches the running server. Whenever
``Preferences.xml`` is regenerated (container re-created without its ``/config`` volume, database
restored without the preferences, reinstall) Plex gets a *new* machineIdentifier, and every smart
collection created before that moment keeps the old one. The collection still reports its cached
``childCount``, but ``/children`` is empty - so its Home hub is empty as well and the row vanishes
from Plex Home (e.g. ``New Movies``, ``Older Movies Added``). Nothing in the Kometa log complains:
Kometa compares only the query part of the filter, which is still correct.

The filter itself is intact - only the server id in front of it is wrong - so the repair is one PUT
per collection, exactly what Kometa does when the filter of a smart collection changes:

    PUT /library/collections/<ratingKey>/items?uri=server://<current id>/...

Smart playlists are handled the same way (``PUT /playlists/<ratingKey>/items?uri=...``).

Usage (the token is read from the Kometa config, no root needed):

    python3 plex-smart-filter-repair.py                    # dry run, lists every stale filter
    python3 plex-smart-filter-repair.py --apply            # rewrite the URIs, then verify
    python3 plex-smart-filter-repair.py --sections 4       # movies only

Background and diagnosis: docs/plex-smart-filter-machine-id.md.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path

KOMETA_CONFIG = Path("/home/felix/kometa/config/config.yml")
DEFAULT_URL = "http://localhost:32400"
DEFAULT_SECTIONS = (4, 5)
SERVER_ID = re.compile(r"^server://([0-9a-f]{40})/")
API_TIMEOUT = 120


@dataclass(frozen=True)
class StaleFilter:
    """One smart collection/playlist whose filter URI names a foreign Plex server id."""

    kind: str
    section: int
    rating_key: int
    title: str
    stale_id: str
    content: str

    def repaired(self, current_id: str) -> str:
        """Return the stored filter URI with the stale server id replaced."""
        return SERVER_ID.sub(f"server://{current_id}/", self.content, count=1)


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
    with urllib.request.urlopen(request, timeout=API_TIMEOUT) as response:
        return json.load(response)["MediaContainer"]


def put(url: str, token: str, path: str) -> None:
    request = urllib.request.Request(
        url + path,
        headers={"Accept": "application/json", "X-Plex-Token": token},
        method="PUT",
    )
    with urllib.request.urlopen(request, timeout=API_TIMEOUT) as response:
        response.read()


def machine_identifier(url: str, token: str) -> str:
    """The machineIdentifier the running Plex server answers with right now."""
    return api(url, token, "/identity")["machineIdentifier"]


def children_count(url: str, token: str, kind: str, rating_key: int) -> int:
    """Number of items Plex actually resolves for a smart collection/playlist."""
    key = "library/collections" if kind == "collection" else "playlists"
    container = api(url, token, f"/{key}/{rating_key}/children")
    return int(container.get("size", len(container.get("Metadata", []))))


def find_stale(
    url: str, token: str, current_id: str, sections: tuple[int, ...]
) -> list[StaleFilter]:
    """Collect every smart collection/playlist whose filter names another server id."""
    stale: list[StaleFilter] = []
    for section in sections:
        container = api(url, token, f"/library/sections/{section}/collections")
        for item in container.get("Metadata", []):
            content = item.get("content") or ""
            match = SERVER_ID.match(content)
            if not match or match.group(1) == current_id:
                continue
            stale.append(
                StaleFilter(
                    kind="collection",
                    section=section,
                    rating_key=int(item["ratingKey"]),
                    title=item.get("title", "?"),
                    stale_id=match.group(1),
                    content=content,
                )
            )
    for item in api(url, token, "/playlists").get("Metadata", []):
        content = item.get("content") or ""
        match = SERVER_ID.match(content)
        if not match or match.group(1) == current_id:
            continue
        if item.get("smart") not in ("1", 1, True):
            continue
        stale.append(
            StaleFilter(
                kind="playlist",
                section=int(item.get("librarySectionID") or 0),
                rating_key=int(item["ratingKey"]),
                title=item.get("title", "?"),
                stale_id=match.group(1),
                content=content,
            )
        )
    return stale


def print_plan(stale: list[StaleFilter], url: str, token: str, current_id: str) -> None:
    print(f"current machineIdentifier: {current_id}")
    if not stale:
        print("no stale smart filters found")
        return
    print(f"{'kind':<11}{'sec':>4}{'ratingKey':>11}  {'items':>5}  {'title':<30} stale id")
    for entry in stale:
        items = children_count(url, token, entry.kind, entry.rating_key)
        print(
            f"{entry.kind:<11}{entry.section:>4}{entry.rating_key:>11}  {items:>5}  "
            f"{entry.title:<30} {entry.stale_id}"
        )


def apply_fix(url: str, token: str, stale: list[StaleFilter], current_id: str) -> int:
    """Rewrite every stale filter URI and return the number of entries still broken."""
    failures = 0
    for entry in stale:
        path = (
            f"/library/collections/{entry.rating_key}/items"
            if entry.kind == "collection"
            else f"/playlists/{entry.rating_key}/items"
        )
        uri = urllib.parse.urlencode({"uri": entry.repaired(current_id)})
        try:
            put(url, token, f"{path}?{uri}")
        except Exception as error:  # noqa: BLE001 - report and keep repairing the rest
            print(f"  FAILED  {entry.title}: {error}")
            failures += 1
            continue
        time.sleep(1)
        resolved = children_count(url, token, entry.kind, entry.rating_key)
        status = "ok" if resolved else "EMPTY"
        failures += 0 if resolved else 1
        print(f"  {status:<6}  {entry.title:<30} {resolved} item(s)")
    return failures


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument(
        "--apply", action="store_true", help="rewrite the stale filter URIs instead of listing them"
    )
    parser.add_argument(
        "--sections",
        type=int,
        nargs="+",
        default=list(DEFAULT_SECTIONS),
        help="library section keys to inspect (default: 4 5)",
    )
    args = parser.parse_args()

    url, token = plex_credentials()
    current_id = machine_identifier(url, token)
    stale = find_stale(url, token, current_id, tuple(args.sections))
    print_plan(stale, url, token, current_id)

    if not args.apply:
        print("\nDRY RUN - nothing written. Re-run with --apply.")
        return 0

    print(f"\nrepairing {len(stale)} smart filter(s)")
    failures = apply_fix(url, token, stale, current_id)
    remaining = find_stale(url, token, current_id, tuple(args.sections))
    if failures or remaining:
        print(f"\n{failures} repair(s) did not resolve; {len(remaining)} stale filter(s) left")
        return 1
    print("\nall smart filters point at this server - restart Plex if a Home hub stays empty")
    return 0


if __name__ == "__main__":
    sys.exit(main())
