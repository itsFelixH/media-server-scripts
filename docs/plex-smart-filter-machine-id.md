# Empty smart collections after a Plex machineIdentifier change

**Symptom.** *New Movies*, *Older Movies Added*, *What Should I Watch?*, *Late Night*, *Weekend
Blockbusters*, *Date Night*, *Easy Watching* and *In the Feels* (plus on TV: *New Episodes*, *Older
Shows Added*, *What Should I Watch?*, *Binge-Worthy*, *Catch Up*, *Apple TV+*, *Netflix*, *Disney+*)
never appear on Plex Home — not even directly after *Continue Watching*. They are pinned
(`promotedToOwnHome`), they sit inside the hub band (see
[`plex-hub-order-collapse.md`](plex-hub-order-collapse.md)) and Kometa reports them as unchanged.
In the library grid the collection still advertises a count, but opening it lists **nothing**.

**What is stored.** A smart collection is not a set of rows: its filter is one absolute URI

```
server://<machineIdentifier>/com.plexapp.plugins.library/library/sections/4/all
    ?type=1&limit=50&sort=addedAt%3Adesc&addedAt%3E%3E=-92d&and=1&…&label!=171171
```

and Plex resolves it only while `<machineIdentifier>` is the server it is currently running on. That
URI is the `content` attribute of `/library/collections/<ratingKey>` (smart playlists:
`/playlists/<ratingKey>`).

**Why it breaks.** `machineIdentifier` comes from `Preferences.xml` and is regenerated whenever Plex
loses its preferences — container re-created without its `/config` volume, database restored without
the preferences, reinstall. Measured here: on **2026-11-22** the id changed from `adb4f699…` to
`0a96cef1…`. The Kometa run at 04:00 UTC that morning re-wrote `HBO`'s filter (its `updated_at` is
`2026-11-22 04:03`) and stamped it with the *new* id, while every collection whose filter did not
change kept the old one — that split **is** the observed pattern: the collections that had not been
touched since November were empty, everything else fine.

The tell-tale trio (empty hub, healthy filter, no log line) comes from three separate places:

| Endpoint | What it reports |
| --- | --- |
| `/library/collections/<ratingKey>` | cached `childCount` — looks healthy (e.g. `19`) |
| `/library/collections/<ratingKey>/children` | `size="0"` — nothing resolves |
| `/hubs?count=30` | the hub with `size="0"`, so the client renders no row at all |

Kometa never notices: it compares only the query part of the filter (`smart_filter()` strips
everything up to the first `?`), which is still correct.

**The fix.** Rewrite the stored URI with the current id — one PUT per collection, exactly the call
Kometa makes when a smart filter changes:

```
PUT /library/collections/<ratingKey>/items?uri=server://<current id>/com.plexapp.plugins.library/library/sections/<key>/all?…
PUT /playlists/<ratingKey>/items?uri=…            # smart playlists
```

Scripted, with a dry run and a before/after item count per collection:

```bash
python3 plex-smart-filter-repair.py            # list every stale filter
python3 plex-smart-filter-repair.py --apply    # rewrite the URIs and verify
```

Then restart Plex (`sudo systemctl restart plexmediaserver`). The repaired filters work immediately —
`/children` returned items seconds after the PUT — but the **Home hubs are cached** and kept
reporting `size=0` until the restart; afterwards every row was populated:

```
custom.collection.4.23590.23590    New Movies            size=11
custom.collection.4.26327.26327    Older Movies Added    size=1
custom.collection.4.26328.26328    What Should I Watch?  size=20
custom.collection.4.26329.26329    Late Night            size=26
custom.collection.5.23594.23594    New Episodes          size=20
custom.collection.5.29973.29973    Catch Up              size=20
```

**Diagnosis without the script.**

```bash
curl -s "http://localhost:32400/identity?X-Plex-Token=$PLEX_TOKEN" | grep -o 'machineIdentifier="[^"]*"'
curl -s "http://localhost:32400/library/metadata/23590?X-Plex-Token=$PLEX_TOKEN" | grep -o 'content="server://[^/]*'
curl -s "http://localhost:32400/library/collections/23590/children?X-Plex-Token=$PLEX_TOKEN" | grep -o 'size="[0-9]*"'
```

Two different ids in the first two lines ⇒ this bug. Same id but `size="0"` ⇒ something else (check
whether the filter itself still matches: run the query part of `content` as a `/library/sections/…`
search).

**Prevention.** `healthcheck.sh` (every 30 min) now carries a guard: it reads the running
`machineIdentifier` from `/identity`, compares it with the `content` prefix of every movie/show
collection and smart playlist, and raises `N smart filter(s) point at a stale Plex server id` (with a
`STALE-FILTER:` block naming each title and its stale id in `logs/healthcheck/healthcheck_*.log`) as
soon as the ids diverge — i.e. on the first check after a restore, reinstall or container re-create,
instead of weeks later when a hub quietly stops rendering. Repair with
`plex-smart-filter-repair.py --apply` and restart Plex afterwards.

Run the dry run by hand after any Plex restore, reinstall or container re-create, and whenever a
*group* of unrelated smart collections disappears at once. The nightly Kometa run cannot heal it: an
unchanged filter is never re-written, so a stale URI survives forever.
