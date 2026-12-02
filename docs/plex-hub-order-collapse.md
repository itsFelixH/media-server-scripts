# Plex hub order collapse — why Home rows ignore `sort_title`

**Symptom.** Collections carry correct `sort_title` values (`+01_01_…`, `+01_02_…`), Kometa logs
`Hub Moved: <title>` for every hub during *Sorting Recommendation Hubs*, and still the rows on the
Plex Home screen and in *Manage Recommendations* come out in the wrong order — often drifting a
little further with each run.

**What is really stored.** Plex keeps the row order of a library's hubs in its SQLite library
database:

```
hub_templates(section, identifier, title, home_visibility, recommended_visibility, "order")
```

`"order"` is a float. Every reorder request

```
PUT /hubs/sections/<key>/manage/<hubIdentifier>/move?after=<otherHubIdentifier>
```

does not move rows in a list — the server picks a new float **bisected between the neighbours** of
the target hub. Plex Web's drag-and-drop in *Manage Recommendations* and Kometa's
`auto_sort_hubs: sort_title` both use that same endpoint.

**Why it breaks.** Repeatedly inserting hubs into the same neighbourhood halves the gap every time.
After enough attempts the float runs out of precision and several hubs land on the *same* value:

```
1000.00000000001    New Movies, Most Watched, What Should I Watch?, Late Night, Weekend, …
1000.00000000002    Oscar Winners, Best of the 2020s, Older Movies Added
1000.00000000003    Easy Watching, Documentary, Animation, In the Feels
```

Within one value the order is arbitrary. Worse, the next move is bisected against a neighbour whose
position means nothing, so the result is unrelated to the anchor — e.g. asking to put *Older Movies
Added* right after *New Movies* moved it to position 11 instead of position 3 (HTTP 200, no error).
Diagnosis is easy: the request succeeds, the log says "moved", the order never matches.

Things that do **not** help: re-running Kometa, restarting Plex, toggling `promotedToOwnHome`, or
deleting and re-promoting the hub. They reproduce (or worsen) the same collapsed numbers.

**The fix.** Renumber `hub_templates."order"` with evenly spaced values in the desired sequence, then
restart Plex. Bisection has room again and every subsequent Kometa run keeps the order stable.

```bash
# dry run — shows the plan, writes nothing
~/kometa/scripts/fix-hub-order.sh

# apply to one library (stops/starts Plex, backs up the DB first)
~/kometa/scripts/fix-hub-order.sh --section Movies --apply --yes
```

The script orders the custom hubs by collection `sort_title` (the same order Kometa aims for) and
spreads them inside the numeric band the custom hubs already occupy, so built-in rows such as
*Continue Watching* (1000) and *Recently Released* (2000) keep their place.

**Inspect manually.**

```bash
DB="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"
sudo sqlite3 -column "$DB" \
  'SELECT "order", title, home_visibility FROM hub_templates WHERE identifier LIKE "custom.collection.%" ORDER BY section, "order";'
```

Rows sharing an `"order"` value are the ones that cannot be ordered reliably.

**Observed here (Dec 2026).** Movies (section 4) had all 20 custom hubs collapsed into
`1000.00000000001 … 1000.00000000006`; TV (section 5) still had distinct values, which is why the
TV Home block sorted correctly while Movies did not. Renumbering Movies to
`1100 … 1775` fixed both the Home block and *Manage Recommendations*, and the next Kometa run
returned the same order instead of scrambling it.

**Related.** [`kometa-plex-emoji-collection-removal-bug.md`](kometa-plex-emoji-collection-removal-bug.md)
covers a separate Plex-side quirk with emoji collection titles.

