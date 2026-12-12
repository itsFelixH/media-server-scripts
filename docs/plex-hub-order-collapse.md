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

**A row that is missing entirely is a different bug.** An empty hub is invisible no matter what its
`"order"` says, so check the smart filter's `machineIdentifier` before renumbering anything:
[`plex-smart-filter-machine-id.md`](plex-smart-filter-machine-id.md).

**The fix.** Two parts: stop Kometa from re-driving the ordering, and renumber the rows once.

`settings.auto_sort_hubs` in `~/kometa/config/config.yml` must stay **blank**. While it is set
(`sort_title`, `alpha`, `configured`, …) `kometa.py` calls `sort_collection_hubs` on *every* untargeted
full run — the nightly 05:00 run included — and that function chain-moves every collection hub
(`PUT /hubs/sections/<key>/manage/<id>/move?after=<previous hub>`), so ~20 chained bisections halve the
gaps of a band until the values tie. Measured 2026-12-02: a band freshly renumbered to `1100 … 1775`
came out of one run as 18 rows on `1092.76` and two on `1050`. With the key blank the *Sorting
Recommendation Hubs* block disappears from the log entirely and Plex keeps whatever `"order"` values the
table holds.

Then renumber `hub_templates."order"` with evenly spaced values in the desired sequence and restart Plex.
Re-run it whenever collection sort titles change — it reads `metadata_items.title_sort`, so the
`+NN_NN_…` prefixes stay the single source of truth for both the library grid and the Home rows.

Stop Plex first (it rewrites the table on shutdown), back up the library DB, then let SQLite generate
one `UPDATE` per custom hub in `title_sort` order, spread across a free band — here `1100 … 1775`
inside the 1000 (*Continue Watching*) … 2000 (*Recently Released*) range Movies uses:

```bash
DB="/var/lib/plexmediaserver/Library/Application Support/Plex Media Server/Plug-in Support/Databases/com.plexapp.plugins.library.db"

sudo systemctl stop plexmediaserver
sudo sqlite3 "$DB" ".backup \"$DB-huborder-$(date +%Y%m%d-%H%M%S).db\""

cat > /tmp/hub-order.sql <<'SQL'
-- Movies (section 4): 1100 … 1775, inside the 1000 Continue Watching … 2000 Recently Released gap
CREATE TEMP TABLE neworder_movies AS
SELECT h.identifier AS identifier,
       1100.0 + (ROW_NUMBER() OVER (ORDER BY c.title_sort, c.title) - 1)
              * ((1775.0 - 1100.0) / (COUNT(*) OVER () - 1)) AS new_order
  FROM hub_templates h
  JOIN metadata_items c ON h.identifier = 'custom.collection.' || h.section || '.' || c.id
 WHERE h.section = 4 AND h.identifier LIKE 'custom.collection.%';

-- TV Shows (section 5): 1100 … 1900, inside the same 1000 … 2000 gap Movies uses. TV's built-in rows
-- also start at 1000 (Continue Watching), so a band *below* 1000 puts every custom row above Continue
-- Watching and leaves it as the very last row of the library.
CREATE TEMP TABLE neworder_tv AS
SELECT h.identifier AS identifier,
       1100.0 + (ROW_NUMBER() OVER (ORDER BY c.title_sort, c.title) - 1)
                * ((1900.0 - 1100.0) / (COUNT(*) OVER () - 1)) AS new_order
  FROM hub_templates h
  JOIN metadata_items c ON h.identifier = 'custom.collection.' || h.section || '.' || c.id
 WHERE h.section = 5 AND h.identifier LIKE 'custom.collection.%';

UPDATE hub_templates
   SET "order" = (SELECT new_order FROM neworder_movies
                   WHERE neworder_movies.identifier = hub_templates.identifier)
 WHERE identifier IN (SELECT identifier FROM neworder_movies);

UPDATE hub_templates
   SET "order" = (SELECT new_order FROM neworder_tv
                   WHERE neworder_tv.identifier = hub_templates.identifier)
 WHERE identifier IN (SELECT identifier FROM neworder_tv);
SQL

# optional dry run against a copy so Plex can stay up while you eyeball the result
sudo sqlite3 "$DB" ".backup /tmp/dbpreview.db"
sudo sqlite3 /tmp/dbpreview.db < /tmp/hub-order.sql
sudo sqlite3 -column /tmp/dbpreview.db 'SELECT h.section, printf("%.2f", h."order"), c.title_sort
  FROM hub_templates h
  JOIN metadata_items c ON h.identifier = "custom.collection." || h.section || "." || c.id
 WHERE h.identifier LIKE "custom.collection.%"
 ORDER BY h.section, h."order";'

sudo sqlite3 "$DB" < /tmp/hub-order.sql     # apply
sudo systemctl start plexmediaserver
```

Check the dry-run output before applying: one row per collection, ascending values in `+NN_NN_…` order,
none outside its band. Use a band the built-in rows leave free: **both** sections keep their custom rows
in `1100 … 1900`, inside the 1000 (*Continue Watching*) … 2000 (*Recently Released*) gap, so the curated
rows come after Continue Watching and still before the remaining built-ins. After applying, prove there
are no ties and then prove stability:

```bash
sudo sqlite3 -column "$DB" 'SELECT section, COUNT(*) AS hubs, COUNT(DISTINCT "order") AS values,
  printf("%.2f", MIN("order")), printf("%.2f", MAX("order"))
  FROM hub_templates WHERE identifier LIKE "custom.collection.%" GROUP BY section;'
# expect hubs = values (24/24 in Movies, 23/23 in TV since 2026-12-11) and MIN/MAX inside the band

docker exec kometa python kometa.py -r -is 2>&1 | grep -c "Sorting Recommendation Hubs"   # expect 0
```

A helper script (`fix-hub-order.sh`) used to automate exactly this; it was retired 2026-12-02 because
the renumber is a manual repair rather than a scheduled job. The repair is scripted again as
[`plex-hub-renumber.py`](../plex-hub-renumber.py), which is the preferred route:

```bash
sudo python3 ~/kometa/scripts/plex-hub-renumber.py            # dry run: prints old -> new
sudo python3 ~/kometa/scripts/plex-hub-renumber.py --apply    # stop Plex, back up the DB, renumber, start Plex
```

It reads the order from the Plex API (`titleSort`, i.e. `metadata_items.title_sort`), spaces every
`custom.collection.*` hub of sections 4 and 5 evenly inside `1000 … 2000`, writes a `.backup` copy of the
library DB to `/home/felix/plex-db-backups/` before touching the table, and finishes with a ties check
(`hubs` must equal `distinct`). Keep the SQL above for the cases where you want to see or hand-edit the
statements.

**Two orderings, two different values.** The library screen and the Home screen do *not* read the same
column, which is why one can look right while the other is scrambled:

| Screen | Ordered by | Written by |
|---|---|---|
| Library → *Collections* grid, and the collection rows of the *Recommended* tab | `metadata_items.title_sort` | Kometa `sort_title` |
| Plex Home rows, *Manage Recommendations* | `hub_templates."order"` | the renumber recipe above (`auto_sort_hubs` left blank); Plex bisection on manual drag-and-drop only |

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
built-in rows (1000+), fixed both screens — but only until the next Kometa run.

> **Fixed again 2026-12-11.** The TV band was still negative from that first repair, which is why
> *Continue Watching* (`tv.inprogress.5`, `"order"` = 1000) sat **last** in the TV library while it sat
> **first** in Movies: all 22 custom TV rows (`-16250 … 250`) sorted above it. Both sections are now
> renumbered into `1100 … 1900` (`1100 + i × 38.095`) with Plex stopped, so *Continue Watching* is row 1
> in both libraries, followed by the collections in `title_sort` order. A second run of the same repair
> later that day (three new collections, now scripted as `plex-hub-renumber.py`) re-spaced the bands to
> `1040 … 1960` (24 Movies hubs) and `1041.667 … 1958.333` (23 TV hubs) — same rule, different spacing
> because the hub counts changed. The built-ins keep
> `1000 / 2000 / 3000 …`, so a custom band must stay strictly inside 1000 … 2000 — never below 1000.
>
> Two things to remember when the rows look wrong again:
>
> - **New collections land outside the band.** Plex appends a freshly created hub at a high value
>   (*Mind-Bending* and *Netflix* arrived at `10000` / `11000`, i.e. after every built-in row) until the
>   renumber absorbs them. Re-run it after adding collections, not only after changing sort titles.
> - **A Plex restart refreshes `hub_templates.title` from `metadata_items.title`.** After the restart on
>   2026-12-11 the cached titles lost their stale emoji prefixes (`🗓️ New Movies` → `New Movies`);
>   the `"order"` values were untouched.

That second half was measured on 2026-12-02, after the collection `sort_title`s were reworked: one full
`kometa.py -r -is` run with `auto_sort_hubs: sort_title` turned the fresh `1100 … 1775` band (20 distinct
values) into 15 ties at `1191.96`, and a second run turned a re-applied band into 18 ties at `1092.76`.
`settings.auto_sort_hubs` is therefore left blank, which removes the *Sorting Recommendation Hubs* block
from the log; a run after the renumber now leaves `1040.00 … 1960.00` (24/24 distinct in Movies, 23/23 in
TV) untouched. Re-check with the `hub_templates` query above if rows start drifting: ties show up as repeated
`"order"` values.

**Related.** [`kometa-plex-emoji-collection-removal-bug.md`](kometa-plex-emoji-collection-removal-bug.md)
covers a separate Plex-side quirk with emoji collection titles.

