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

Stop Plex first (it rewrites the table on shutdown), back up the library DB, then let SQLite generate
one `UPDATE` per custom hub in `title_sort` order, spread across a free band — here `1100 … 1775`
inside the 1000 (*Continue Watching*) … 2000 (*Recently Released*) range Movies uses:

```bash
DB="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"

sudo systemctl stop plexmediaserver
sudo sqlite3 "$DB" ".backup '$DB-huborder-$(date +%Y%m%d-%H%M%S).db'"

# generate the statements (review before applying)
sudo sqlite3 "$DB" <<'SQL' | tee /tmp/hub-order.sql
SELECT printf('UPDATE hub_templates SET "order" = %.4f WHERE identifier = ''%s'';',
              low + (rn - 1) * ((high - low) / (total - 1)), identifier)
  FROM (SELECT h.identifier,
               ROW_NUMBER() OVER (ORDER BY c.title_sort, c.title) AS rn,
               COUNT(*) OVER () AS total,
               1100.0 AS low, 1775.0 AS high          -- band to spread into
          FROM hub_templates h
          JOIN metadata_items c
            ON h.identifier = 'custom.collection.' || h.section || '.' || c.id
         WHERE h.section = 4                        -- 4 = Movies, 5 = TV Shows
           AND h.identifier LIKE 'custom.collection.%')
 ORDER BY rn;
SQL

sudo sqlite3 "$DB" < /tmp/hub-order.sql     # apply
sudo systemctl start plexmediaserver
```

Check `/tmp/hub-order.sql` before applying: one statement per collection, ascending values, in
`+NN_NN_…` order, none outside the band. Use a band the built-in rows leave free — Movies sit between
1000 and 2000, TV's hubs live below its built-ins (hence the negative values `-16250 … 250`).

A helper script (`fix-hub-order.sh`) used to automate exactly this; it was retired 2026-12-02 because
the renumber is a one-off repair rather than routine maintenance, so the recipe above is the manual
equivalent.

**Two orderings, two different values.** The library screen and the Home screen do *not* read the same
column, which is why one can look right while the other is scrambled:

| Screen | Ordered by | Written by |
|---|---|---|
| Library → *Collections* grid, and the collection rows of the *Recommended* tab | `metadata_items.title_sort` | Kometa `sort_title` |
| Plex Home rows, *Manage Recommendations* | `hub_templates."order"` | Plex (bisection), driven by Kometa's `auto_sort_hubs` |

The library grid needs no maintenance: this PMS build has no collection-sort preference
(`/library/sections/<key>/prefs` returns no `collectionSort`, and `view_settings` is empty), and Plex
Web requests the default `sort=titleSort:asc`, so the grid follows `title_sort` as long as every
collection carries the `+NN_NN_…` prefix. Only `hub_templates."order"` collapses and needs the repair
above.

Note the difference between the two sort parameters when debugging: `?sort=titleSort:asc` (the
default, and what the UI's *Title* option resolves to) uses `title_sort`, whereas `?sort=title:asc`
sorts by the visible title and therefore ignores the `+NN_NN` prefixes completely.

**Inspect manually.**

```bash
DB="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"
sudo sqlite3 -column "$DB" \
  'SELECT "order", title, home_visibility FROM hub_templates WHERE identifier LIKE "custom.collection.%" ORDER BY section, "order";'

# library-screen order (titleSort) — must match the +NN_NN_ scheme
curl -s -H "X-Plex-Token: $PLEX_TOKEN" \
  "$PLEX_URL/library/sections/4/collections?X-Plex-Container-Size=500" | jq -r '.MediaContainer.Metadata[].titleSort'
```

Rows sharing an `"order"` value are the ones that cannot be ordered reliably.

**Observed here (Dec 2026).** Movies (section 4) had all 20 custom hubs collapsed into
`1000.00000000001 … 1000.00000000006`. TV (section 5) had a partial collapse of its own: 23 hubs on
only 13 distinct values, ten of them tied at `-11680.2597045899`, which is why *New Season Started* and
*Returning Shows* kept swapping places. Renumbering Movies to `1047.619048 … 1952.380952` inside the
1000 (*Continue Watching*) … 2000 (*Recently Released*) band, and TV to `-16250 … 250` below its
built-in rows (1000+), fixed both the Home block and *Manage Recommendations*, and the following
Kometa runs returned the same order instead of scrambling it. Re-check with the `hub_templates` query
above if rows start drifting: ties show up as repeated `"order"` values.

**Related.** [`kometa-plex-emoji-collection-removal-bug.md`](kometa-plex-emoji-collection-removal-bug.md)
covers a separate Plex-side quirk with emoji collection titles.

