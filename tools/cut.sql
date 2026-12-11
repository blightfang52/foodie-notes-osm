-- Cuts one US state's food and drink places from a Geofabrik OpenStreetMap extract into a SQLite file.
-- Run by cut-states.ps1, which replaces __PBF__, __DB__, __STATE__, __RELEASE__ and __EDITS__ (a CSV
-- of each place's last edit, from osmium: DuckDB's reader doesn't read edit dates).
-- Only OpenStreetMap data: nothing else is read or joined (the published files are OpenStreetMap's,
-- under the ODbL; see the README).
LOAD spatial; LOAD sqlite;
SET preserve_insertion_order = false;

-- Places to eat and drink with a name: as points, or as building outlines.
CREATE TEMP TABLE food AS
  SELECT kind, id, tags, refs, lat, lon FROM ST_ReadOSM('__PBF__')
  WHERE kind IN ('node', 'way') AND tags['name'] IS NOT NULL AND (
    tags['amenity'] IN ('restaurant', 'cafe', 'fast_food', 'bar', 'pub', 'ice_cream', 'food_court', 'biergarten')
    OR tags['shop'] IN ('bakery', 'pastry', 'confectionery', 'tea', 'coffee', 'deli', 'chocolate'));

-- An outline's position: the average of its corners, read in a second pass over the file.
CREATE TEMP TABLE refs AS SELECT DISTINCT unnest(refs) AS ref FROM food WHERE kind = 'way';
CREATE TEMP TABLE corners AS
  SELECT n.id, n.lat, n.lon FROM ST_ReadOSM('__PBF__') n SEMI JOIN refs r ON n.id = r.ref WHERE n.kind = 'node';

-- When each place was last edited ("n123", "2024-05-01"): one not touched in years is likelier gone.
CREATE TEMP TABLE edits AS
  SELECT id, edited FROM read_csv('__EDITS__', header = true, columns = {'id': 'VARCHAR', 'edited': 'VARCHAR'});

-- checked: when a mapper last confirmed it was there (check_date, YYYY-MM-DD or YYYY-MM); edited: its
-- last edit. The app hides places with neither in years.
ATTACH '__DB__' AS s (TYPE SQLITE);
CREATE TABLE s.places AS
  SELECT p.*, e.edited FROM (
    SELECT 'n' || id AS id, tags['name'] AS name, lat, lon AS lng,
      coalesce(tags['amenity'], tags['shop']) AS kind, tags['cuisine'] AS cuisine, tags['opening_hours'] AS hours,
      left(coalesce(tags['check_date'], tags['check_date:opening_hours'], tags['survey:date']), 10) AS checked
    FROM food WHERE kind = 'node'
    UNION ALL
    SELECT 'w' || w.id, any_value(w.tags['name']), avg(c.lat), avg(c.lon),
      any_value(coalesce(w.tags['amenity'], w.tags['shop'])), any_value(w.tags['cuisine']), any_value(w.tags['opening_hours']),
      any_value(left(coalesce(w.tags['check_date'], w.tags['check_date:opening_hours'], w.tags['survey:date']), 10))
    FROM (SELECT id, tags, unnest(refs) AS ref FROM food WHERE kind = 'way') w JOIN corners c ON c.id = w.ref
    GROUP BY w.id
  ) p LEFT JOIN edits e ON e.id = p.id
  ORDER BY round(p.lat, 2), round(p.lng, 2);
CREATE TABLE s.meta AS SELECT * FROM (VALUES
  ('format', '2'), ('release', '__RELEASE__'), ('state', '__STATE__'),
  ('credit', '© OpenStreetMap contributors'), ('licence', 'ODbL 1.0, https://www.openstreetmap.org/copyright')) t(key, value);
