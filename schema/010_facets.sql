-- Lacunari — facets. Apply after 009_federation.sql.
--
-- ── Text is not enough ───────────────────────────────────────────────────────
-- Full-text search finds documents that mention Arnhem. It cannot answer:
--
--   which photographs were taken within 5 km of that bridge?
--   which source files define lac_claimable, and which call it?
--   what did we ingest that has no date on it at all?
--   which PDFs came out of the same scanner in the same week?
--
-- Those are questions about STRUCTURE, and the answers are already sitting in
-- the files: EXIF in a photograph, symbols and imports in a source file, keys
-- in a JSON document, the producer string in a PDF. Extract them and a
-- collection stops being a pile of text.
--
-- ── Typed on purpose ─────────────────────────────────────────────────────────
-- A facet keeps its value three ways: as text, and — when it parses — as a
-- number and as a timestamp. That is what makes "taken between 1943 and 1945"
-- or "longer than 500 lines" an index scan rather than a full-table cast that
-- throws on the first row that does not parse.
--
-- jsonb was the alternative. It is tidier to write and worse to query: range
-- predicates over jsonb values need a cast per row, and a single malformed
-- value poisons the whole query. Facets are read far more often than written.

SET client_min_messages = warning;

BEGIN;

CREATE TABLE IF NOT EXISTS lac_doc_facets (
  doc_hash   text        NOT NULL REFERENCES lac_docs(hash) ON DELETE CASCADE,
  key        text        NOT NULL,        -- 'exif.gps_lat', 'code.symbol', 'pdf.producer'
  value      text        NOT NULL,
  value_num  numeric,                     -- set when the value parses as a number
  value_ts   timestamptz,                 -- set when it parses as a time
  extractor  text,
  at         timestamptz NOT NULL DEFAULT now(),
  -- A file can legitimately carry many values for one key: several symbols,
  -- several imports, several authors. The value is part of the key.
  PRIMARY KEY (doc_hash, key, value)
);
CREATE INDEX IF NOT EXISTS lac_doc_facets_key_idx  ON lac_doc_facets (key, value);
CREATE INDEX IF NOT EXISTS lac_doc_facets_num_idx  ON lac_doc_facets (key, value_num) WHERE value_num IS NOT NULL;
CREATE INDEX IF NOT EXISTS lac_doc_facets_ts_idx   ON lac_doc_facets (key, value_ts)  WHERE value_ts IS NOT NULL;
CREATE INDEX IF NOT EXISTS lac_doc_facets_hash_idx ON lac_doc_facets (doc_hash);

-- Parse once, on write. Doing it at query time means every search pays for it
-- and one unparseable row breaks the query for everyone.
CREATE OR REPLACE FUNCTION lac_facet_typed() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  BEGIN
    NEW.value_num := NEW.value::numeric;
  EXCEPTION WHEN others THEN
    NEW.value_num := NULL;
  END;
  BEGIN
    -- Only try when it looks like a date; otherwise '12' becomes a timestamp
    -- and every integer facet turns into a spurious point in time.
    IF NEW.value ~ '^\d{4}[-:/]\d{2}[-:/]\d{2}' THEN
      -- EXIF writes '1944:09:19 14:30:00'. Only the DATE separators may be
      -- rewritten: replacing every colon also destroys the time, and
      -- '1944-09-19 14-30-00' is not a timestamp — so the cast raised, the
      -- handler swallowed it, and every photograph in the collection came out
      -- with no date at all.
      NEW.value_ts := (
        translate(substring(NEW.value from 1 for 10), ':/', '--')
        || substring(NEW.value from 11 for 9)
      )::timestamptz;
    END IF;
  EXCEPTION WHEN others THEN
    NEW.value_ts := NULL;
  END;
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_doc_facets_typed ON lac_doc_facets;
CREATE TRIGGER lac_doc_facets_typed BEFORE INSERT OR UPDATE ON lac_doc_facets
  FOR EACH ROW EXECUTE FUNCTION lac_facet_typed();

-- ── what kinds of thing do we actually hold ──────────────────────────────────
CREATE OR REPLACE VIEW lac_v_facets AS
SELECT key,
       count(*)                       AS values,
       count(DISTINCT doc_hash)       AS documents,
       count(DISTINCT value)          AS distinct_values,
       count(*) FILTER (WHERE value_num IS NOT NULL) AS numeric_values,
       count(*) FILTER (WHERE value_ts  IS NOT NULL) AS date_values,
       min(value_num)                 AS min_num,
       max(value_num)                 AS max_num,
       min(value_ts)                  AS earliest,
       max(value_ts)                  AS latest
FROM lac_doc_facets
GROUP BY key;

COMMENT ON VIEW lac_v_facets IS 'The shape of what has been extracted: which keys exist, and their ranges.';

-- ── code, treated as first-class material ────────────────────────────────────
-- A codebase is a collection like any other. Once symbols and imports are
-- facets, "where is this defined" and "what depends on it" are the same query
-- shape as "which photos are from 1944".
CREATE OR REPLACE VIEW lac_v_symbols AS
SELECT f.value                         AS symbol,
       d.hash,
       left(d.hash, 12)                AS short_hash,
       COALESCE(d.title, '(untitled)') AS file,
       (SELECT lf.value FROM lac_doc_facets lf
         WHERE lf.doc_hash = d.hash AND lf.key = 'code.language' LIMIT 1) AS language,
       f.key                           AS kind    -- code.symbol | code.import
FROM lac_doc_facets f
JOIN lac_docs d ON d.hash = f.doc_hash
WHERE f.key IN ('code.symbol', 'code.import');

COMMENT ON VIEW lac_v_symbols IS 'Symbols defined and imported, per file. Approximate: pattern-based, not a parser.';

-- Anything with coordinates, so "what do we have from near here" is answerable.
CREATE OR REPLACE VIEW lac_v_geo AS
SELECT d.hash,
       left(d.hash, 12) AS short_hash,
       COALESCE(d.title, '(untitled)') AS title,
       lat.value_num  AS lat,
       lon.value_num  AS lon,
       COALESCE(taken.value_ts, d.doc_date::timestamptz) AS taken_at
FROM lac_docs d
JOIN lac_doc_facets lat ON lat.doc_hash = d.hash AND lat.key = 'exif.gps_lat'
JOIN lac_doc_facets lon ON lon.doc_hash = d.hash AND lon.key = 'exif.gps_lon'
LEFT JOIN lac_doc_facets taken ON taken.doc_hash = d.hash AND taken.key = 'exif.taken_at'
WHERE lat.value_num IS NOT NULL AND lon.value_num IS NOT NULL;

COMMENT ON VIEW lac_v_geo IS 'Documents that know where they were made.';

-- Great-circle distance in km. Enough for "within 5 km of the bridge" without
-- requiring PostGIS, which most small deployments will not have.
CREATE OR REPLACE FUNCTION lac_km(lat1 numeric, lon1 numeric, lat2 numeric, lon2 numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
  SELECT round((6371 * acos(LEAST(1, GREATEST(-1,
           cos(radians(lat1)) * cos(radians(lat2)) * cos(radians(lon2) - radians(lon1))
         + sin(radians(lat1)) * sin(radians(lat2))
         ))))::numeric, 2)
$$;

-- ── the gaps ─────────────────────────────────────────────────────────────────
-- What a collection is MISSING is usually more actionable than what it has.
CREATE OR REPLACE VIEW lac_v_gaps AS
SELECT
  (SELECT count(*) FROM lac_docs d
    WHERE NOT EXISTS (SELECT 1 FROM lac_doc_facets f WHERE f.doc_hash = d.hash))  AS no_metadata,
  (SELECT count(*) FROM lac_docs WHERE doc_date IS NULL)                          AS no_date,
  (SELECT count(*) FROM lac_docs d
    WHERE d.media_type LIKE 'image/%'
      AND NOT EXISTS (SELECT 1 FROM lac_doc_facets f
                       WHERE f.doc_hash = d.hash AND f.key LIKE 'exif.%'))          AS images_without_exif,
  (SELECT count(*) FROM lac_docs d
    WHERE d.media_type LIKE 'image/%'
      AND NOT EXISTS (SELECT 1 FROM lac_doc_text t WHERE t.doc_hash = d.hash))    AS images_without_ocr,
  (SELECT count(*) FROM lac_docs d
    WHERE NOT EXISTS (SELECT 1 FROM lac_doc_subjects s WHERE s.doc_hash = d.hash)) AS unclassified,
  (SELECT count(*) FROM lac_docs d
    WHERE NOT EXISTS (SELECT 1 FROM lac_doc_text t WHERE t.doc_hash = d.hash))    AS no_text;

COMMENT ON VIEW lac_v_gaps IS 'What the collection is missing — usually more actionable than what it has.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_doc_facets TO lac_member';
    EXECUTE 'GRANT SELECT ON lac_v_facets, lac_v_symbols, lac_v_geo, lac_v_gaps TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_doc_facets TO lac';
    EXECUTE 'GRANT SELECT ON lac_v_facets, lac_v_symbols, lac_v_geo, lac_v_gaps TO lac';
  END IF;
END
$g$;

COMMIT;
