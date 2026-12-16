# Foodie Notes OpenStreetMap data

Restaurant and food-and-drink places for the Foodie Notes Android app, cut from
[OpenStreetMap](https://www.openstreetmap.org) through [Geofabrik](https://download.geofabrik.de)'s
US state extracts. The app downloads the states it needs and uses them on the phone to check the
places it shows from Overture's data (a place OpenStreetMap also has is likelier to be there).

**Only OpenStreetMap data is published here.** Overture's places are in a separate repo,
foodie-notes-data, and nothing else is added or joined.

## What's in it

- `manifest.json`: the current release and one entry per state file (name, size, SHA-256, box).
- State files are attached to [Releases](../../releases): `<state>.sqlite.gz`, a gzipped SQLite
  database. A monthly release has every state; a daily one only the states cut that day, and
  `manifest.json` gives each of the others its own `release` and `filesUrl` (the release it was
  last cut in).
- Each state file has one `places` table: OpenStreetMap's ID (`n` for a point, `w` for a building
  outline, then its number), name, latitude, longitude (an outline's is the average of its
  corners), kind (`amenity` or `shop` value), `cuisine` and `opening_hours`; `checked`, when a
  mapper last confirmed it was there (`check_date`, YYYY-MM-DD or YYYY-MM, often empty); and
  `edited`, the day it was last edited (YYYY-MM-DD, read with osmium). The app treats places with
  neither in years as likely gone. Also `brand` (a chain's name), `diet` (`vegan` or `vegetarian`
  when `diet:vegan` or `diet:vegetarian` is yes or only), and the `outdoor_seating`, `takeaway` and
  `wheelchair` values as `outdoor`, `takeaway` and `wheelchair`. Since format 3, `added`: the day
  it was added, from its first version's date or, edited since, from the latest first-version date
  among places with a lower ID (IDs are handed out in order). Since format 4, `opens`:
  `opening_date` (YYYY-MM-DD, YYYY-MM, YYYY or text such as `future`).
- Since format 4, a second table, `coming`: places not open yet. It has the same columns, plus
  `soon`: `construction`, or `planned` (for `planned:` and `proposed:`). Its kind comes from that
  prefixed tag. Apps that read only `places` don't see these.
- Kept: named places tagged `amenity` = restaurant, cafe, fast_food, bar, pub, ice_cream,
  food_court or biergarten, or `shop` = bakery, pastry, confectionery, tea, coffee, deli or
  chocolate (in `places`). The same values under `construction:`, `planned:` or `proposed:`, with no
  such plain `amenity` or `shop`, go in `coming`.

## Updates

A [job](.github/workflows/update.yml) runs every day at 18:00 UTC. On the 2nd of each month it cuts
every state from Geofabrik's latest extracts with [tools/update.ps1](tools/update.ps1); on other
days only the states in `DAILY_STATES` (California), carrying the rest over. It checks the result:

- no state is missing;
- each state's place count is within 20–25% of the last release;
- every checksum matches.

If every check passes, it publishes the files as a new release, then updates `manifest.json`. If a
check fails, it publishes nothing and the last release stays live. Releases that `manifest.json` no
longer points to are deleted once they're a week old.

To cut by hand, use [tools/cut-states.ps1](tools/cut-states.ps1). It needs the DuckDB CLI (with
its spatial and sqlite extensions) and sqlite3.

## Licence and credit

Data © OpenStreetMap contributors, available under the
[Open Database License (ODbL) 1.0](https://opendatacommons.org/licenses/odbl/1-0/); see
https://www.openstreetmap.org/copyright. These files are a derived database and are published under
the same licence. Changes made: only US food and drink places (open or not yet) with a name are kept, only some tags
are kept, building outlines become one position, and the data is converted to SQLite files, one per
state.

The data is provided as is, without warranty; it is known to contain closed places and errors.
