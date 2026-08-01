-- Lacunari — the web. Apply after 010_facets.sql.
--
-- ── Uploads are not a collection ─────────────────────────────────────────────
-- After ingestion you have documents, text and facets. You can find things.
-- You still cannot answer the questions that actually matter to a research
-- group — or to someone pointed at their own codebase:
--
--   what are we looking at?
--   what are we missing?
--   how is this connected to that?
--   where should we look next?
--
-- Those are questions about RELATIONSHIPS, and nothing so far records any. This
-- builds the web: who and what appears in the corpus, which of them travel
-- together, when each was last seen, and — the useful half — where the shape of
-- what you hold implies something you do not.
--
-- ── Offline, and deliberately so ─────────────────────────────────────────────
-- Everything here is set-based SQL over data you already have. No model, no
-- API key, no network. That is not an ideological position: a research group
-- that can only reason about its own archive when someone's credit card works
-- does not own its archive. An LLM on top of this web is strictly better than
-- an LLM without one — but the web has to stand on its own first.
--
-- ── Built on lac_subjects, not beside it ───────────────────────────────────
-- 008_library already had subjects (person|place|unit|event|topic) with `aka`
-- spellings, and lac_doc_subjects already recorded which document mentions
-- which. Those ARE entities and mentions. A second, parallel entity table would
-- have meant two answers to "who is this", which is the failure mode this whole
-- project exists to avoid. So subjects grow the columns they were missing.

SET client_min_messages = warning;

BEGIN;

-- ── normalisation ────────────────────────────────────────────────────────────
-- Two spellings of one name must collapse to one key. unaccent() is the obvious
-- tool and is avoided on purpose: it is not IMMUTABLE (it depends on a
-- dictionary that can be changed), so it cannot be used in an index or a
-- generated column without lying to the planner. translate() over the Latin-1
-- range is uglier, covers the European names this will actually meet, and is
-- honestly immutable.
CREATE OR REPLACE FUNCTION lac_norm(t text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
  -- btrim last: collapsing punctuation to spaces leaves an edge space, and
  -- ' rose valland ' does not equal 'rose valland', so exact resolution — the
  -- only kind that is ever applied automatically — would miss.
  SELECT btrim(regexp_replace(
           regexp_replace(
             lower(translate(t,
               'ÀÁÂÃÄÅÇÈÉÊËÌÍÎÏÑÒÓÔÕÖÙÚÛÜÝàáâãäåçèéêëìíîïñòóôõöùúûüýÿŠšŽžŸ',
               'AAAAAACEEEEIIIINOOOOOUUUUYaaaaaaceeeeiiiinooooouuuuyySszzY')),
             '[^a-z0-9 ]+', ' ', 'g'),          -- punctuation is not identity
           '\s+', ' ', 'g'))                     -- nor is whitespace
$$;

COMMENT ON FUNCTION lac_norm(text) IS
  'Fold a name to a comparison key: accents, punctuation and spacing removed.';

-- ── subjects grow up ─────────────────────────────────────────────────────────
ALTER TABLE lac_subjects ADD COLUMN IF NOT EXISTS norm        text;
-- Merging is a redirect, never a delete. If two records turn out to be one
-- person, the losing row survives as a pointer so that every citation that ever
-- referred to it still resolves — and so the merge can be undone when the next
-- document says it was two people after all.
ALTER TABLE lac_subjects ADD COLUMN IF NOT EXISTS merged_into integer
  REFERENCES lac_subjects(id) ON DELETE SET NULL;
ALTER TABLE lac_subjects ADD COLUMN IF NOT EXISTS auto        boolean NOT NULL DEFAULT false;

UPDATE lac_subjects SET norm = lac_norm(name) WHERE norm IS NULL;

CREATE OR REPLACE FUNCTION lac_subject_norm() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  NEW.norm := lac_norm(NEW.name);
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_subjects_norm ON lac_subjects;
CREATE TRIGGER lac_subjects_norm BEFORE INSERT OR UPDATE OF name ON lac_subjects
  FOR EACH ROW EXECUTE FUNCTION lac_subject_norm();

CREATE INDEX IF NOT EXISTS lac_subjects_norm_idx   ON lac_subjects (norm, kind);
CREATE INDEX IF NOT EXISTS lac_subjects_merged_idx ON lac_subjects (merged_into)
  WHERE merged_into IS NOT NULL;

-- Fuzzy name matching needs pg_trgm and fuzzystrmatch. Both are optional for
-- the same reason pg_trgm is optional in 008: creating an extension needs
-- privileges a hosted database may withhold. Exact resolution, the web, the
-- timelines and the gaps all work without them; only merge PROPOSALS are lost,
-- so the view is still created — empty — and everything downstream keeps
-- compiling.
CREATE OR REPLACE FUNCTION lac_fuzzy_available() RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_trgm')
     AND EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'fuzzystrmatch')
$$;

-- Follow a merge chain to the surviving record.
CREATE OR REPLACE FUNCTION lac_canonical(sid integer) RETURNS integer
LANGUAGE plpgsql STABLE AS $fn$
DECLARE cur integer := sid; nxt integer; hops integer := 0;
BEGIN
  LOOP
    SELECT merged_into INTO nxt FROM lac_subjects WHERE id = cur;
    EXIT WHEN nxt IS NULL;
    cur := nxt;
    hops := hops + 1;
    -- A merge cycle would otherwise hang every query that touches this row.
    EXIT WHEN hops > 32;
  END LOOP;
  RETURN cur;
END
$fn$;

-- ── the edges ────────────────────────────────────────────────────────────────
-- An edge is an OBSERVATION, not a claim: "these two are named in 7 of the same
-- documents" is a fact about the archive. Whether it means they knew each other
-- is a question for a researcher, which is exactly why the evidence count and
-- the documents behind it stay attached.
CREATE TABLE IF NOT EXISTS lac_subject_links (
  from_id    integer     NOT NULL REFERENCES lac_subjects(id) ON DELETE CASCADE,
  to_id      integer     NOT NULL REFERENCES lac_subjects(id) ON DELETE CASCADE,
  relation   text        NOT NULL DEFAULT 'co_occurs',
                         -- co_occurs | same_place | same_period | asserted
                         -- held_by | transferred_to | depicts | attributed_to
  weight     integer     NOT NULL DEFAULT 1,     -- how many documents support it
  by_whom    text,
  note       text,
  first_seen timestamptz NOT NULL DEFAULT now(),
  last_seen  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (from_id, to_id, relation),
  CONSTRAINT lac_subject_links_distinct CHECK (from_id <> to_id)
);
CREATE INDEX IF NOT EXISTS lac_subject_links_to_idx  ON lac_subject_links (to_id, relation);
CREATE INDEX IF NOT EXISTS lac_subject_links_wt_idx  ON lac_subject_links (relation, weight DESC);

-- ── when is a document from ──────────────────────────────────────────────────
-- Three sources, in order of trust: what a human recorded, what the camera
-- said, what the text claimed. A document with no date at all is a gap, and
-- gaps are the product here — so this deliberately does not invent one.
CREATE OR REPLACE VIEW lac_v_doc_when AS
SELECT d.hash,
       COALESCE(
         d.doc_date,
         (SELECT f.value_ts::date FROM lac_doc_facets f
           WHERE f.doc_hash = d.hash AND f.key = 'exif.taken_at'
             AND f.value_ts IS NOT NULL ORDER BY f.value_ts LIMIT 1),
         (SELECT f.value_ts::date FROM lac_doc_facets f
           WHERE f.doc_hash = d.hash AND f.key = 'entity.date'
             AND f.value_ts IS NOT NULL ORDER BY f.value_ts LIMIT 1)
       ) AS when_date,
       CASE
         WHEN d.doc_date IS NOT NULL THEN 'recorded'
         WHEN EXISTS (SELECT 1 FROM lac_doc_facets f WHERE f.doc_hash = d.hash
                       AND f.key = 'exif.taken_at' AND f.value_ts IS NOT NULL) THEN 'exif'
         WHEN EXISTS (SELECT 1 FROM lac_doc_facets f WHERE f.doc_hash = d.hash
                       AND f.key = 'entity.date' AND f.value_ts IS NOT NULL) THEN 'text'
         ELSE 'unknown'
       END AS date_source
FROM lac_docs d;

COMMENT ON VIEW lac_v_doc_when IS
  'One date per document, and where it came from. Never invented.';

-- ── promoting facets into the web ────────────────────────────────────────────
-- Entity extraction is just another extractor writing entity.person /
-- entity.place / entity.org / entity.work / entity.date facets. This turns
-- those facets into subjects and mentions.
--
-- Resolution is EXACT on the normalised name, and nothing else. Fuzzy matching
-- runs too, but only to propose merges a person or an agent confirms — an
-- archive that silently decides two similar names are one person has destroyed
-- evidence, and you will not find out until it matters.
CREATE OR REPLACE FUNCTION lac_web_promote(who text DEFAULT NULL)
RETURNS TABLE (new_subjects integer, new_mentions integer)
LANGUAGE plpgsql AS $fn$
DECLARE ns integer := 0; nm integer := 0;
BEGIN
  WITH found AS (
    SELECT DISTINCT
           CASE f.key
             WHEN 'entity.person' THEN 'person'
             WHEN 'entity.place'  THEN 'place'
             WHEN 'entity.org'    THEN 'unit'
             WHEN 'entity.work'   THEN 'work'
             WHEN 'entity.event'  THEN 'event'
             ELSE 'topic'
           END                       AS kind,
           btrim(f.value)            AS name
      FROM lac_doc_facets f
     WHERE f.key LIKE 'entity.%'
       AND f.key <> 'entity.date'          -- dates are time, not things
       AND length(btrim(f.value)) BETWEEN 2 AND 120
  ), ins AS (
    INSERT INTO lac_subjects (name, kind, created_by, auto)
    SELECT fo.name, fo.kind, COALESCE(who, 'lac-web'), true
      FROM found fo
     WHERE NOT EXISTS (
       SELECT 1 FROM lac_subjects s
        WHERE s.kind = fo.kind AND s.norm = lac_norm(fo.name))
    ON CONFLICT (name, kind) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO ns FROM ins;

  WITH m AS (
    INSERT INTO lac_doc_subjects (doc_hash, subject_id, confidence, by_whom)
    SELECT DISTINCT f.doc_hash,
           lac_canonical(s.id),
           'matched',
           COALESCE(who, 'lac-web')
      FROM lac_doc_facets f
      JOIN lac_subjects s
        ON s.norm = lac_norm(btrim(f.value))
       AND s.kind = CASE f.key
             WHEN 'entity.person' THEN 'person'
             WHEN 'entity.place'  THEN 'place'
             WHEN 'entity.org'    THEN 'unit'
             WHEN 'entity.work'   THEN 'work'
             WHEN 'entity.event'  THEN 'event'
             ELSE 'topic' END
     WHERE f.key LIKE 'entity.%' AND f.key <> 'entity.date'
    ON CONFLICT (doc_hash, subject_id) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO nm FROM m;

  RETURN QUERY SELECT ns, nm;
END
$fn$;

-- Co-occurrence: two subjects named in the same document. Rebuilt wholesale
-- rather than incrementally, because an incremental count that drifts is worse
-- than a slower one that is right, and this is a batch operation either way.
CREATE OR REPLACE FUNCTION lac_web_link() RETURNS integer
LANGUAGE plpgsql AS $fn$
DECLARE n integer;
BEGIN
  DELETE FROM lac_subject_links WHERE relation = 'co_occurs';

  INSERT INTO lac_subject_links (from_id, to_id, relation, weight, by_whom)
  SELECT a.subject_id, b.subject_id, 'co_occurs', count(*), 'lac-web'
    FROM lac_doc_subjects a
    JOIN lac_doc_subjects b
      ON b.doc_hash = a.doc_hash
     AND b.subject_id > a.subject_id     -- one row per pair, not two
   GROUP BY a.subject_id, b.subject_id
  ON CONFLICT (from_id, to_id, relation)
    DO UPDATE SET weight = excluded.weight, last_seen = now();

  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$fn$;

-- ── what are we looking at ───────────────────────────────────────────────────
CREATE OR REPLACE VIEW lac_v_hotspots AS
SELECT s.id,
       s.name,
       s.kind,
       count(DISTINCT ds.doc_hash)                          AS documents,
       (SELECT count(*) FROM lac_subject_links l
         WHERE l.relation = 'co_occurs'
           AND (l.from_id = s.id OR l.to_id = s.id))         AS connections,
       count(DISTINCT c.source_id)                           AS sources,
       min(w.when_date)                                      AS earliest,
       max(w.when_date)                                      AS latest
FROM lac_subjects s
JOIN lac_doc_subjects ds  ON ds.subject_id = s.id
LEFT JOIN lac_v_doc_when w ON w.hash = ds.doc_hash
LEFT JOIN lac_contributions c ON c.doc_hash = ds.doc_hash
WHERE s.merged_into IS NULL
GROUP BY s.id, s.name, s.kind;

COMMENT ON VIEW lac_v_hotspots IS
  'Every subject with its weight in the archive: documents, connections, independent sources, date span.';

-- ── what are we missing ──────────────────────────────────────────────────────
-- A subject documented in 1942 and 1944 but not 1943 is the single most
-- actionable thing this software can tell you, so it is computed directly
-- rather than left for someone to notice.
CREATE OR REPLACE VIEW lac_v_subject_years AS
SELECT ds.subject_id,
       extract(year FROM w.when_date)::int AS yr,
       count(DISTINCT ds.doc_hash)         AS documents
FROM lac_doc_subjects ds
JOIN lac_v_doc_when w ON w.hash = ds.doc_hash
WHERE w.when_date IS NOT NULL
GROUP BY ds.subject_id, extract(year FROM w.when_date)::int;

CREATE OR REPLACE VIEW lac_v_timeline_gaps AS
WITH span AS (
  SELECT subject_id, min(yr) AS from_yr, max(yr) AS to_yr, count(*) AS years_held
    FROM lac_v_subject_years
   GROUP BY subject_id
  HAVING max(yr) - min(yr) BETWEEN 1 AND 200   -- a span of one year has no interior
     -- Three data points, not two. Two years establish no pattern, so every
     -- year between them is "missing" only in the trivial sense — and one
     -- stray date then manufactures decades of false leads. Indexing this
     -- repo produced exactly that: a spurious 1800 against a 2026 document.
     AND count(*) >= 3
)
SELECT sp.subject_id,
       s.name,
       s.kind,
       g.yr           AS missing_year,
       sp.from_yr,
       sp.to_yr,
       sp.years_held
FROM span sp
JOIN lac_subjects s ON s.id = sp.subject_id
CROSS JOIN LATERAL generate_series(sp.from_yr, sp.to_yr) AS g(yr)
WHERE NOT EXISTS (
        SELECT 1 FROM lac_v_subject_years y
         WHERE y.subject_id = sp.subject_id AND y.yr = g.yr)
  AND s.merged_into IS NULL;

COMMENT ON VIEW lac_v_timeline_gaps IS
  'Years with no document, inside a span the archive otherwise covers. The hole in the middle.';

-- Names close enough to be the same thing, never merged automatically.
DO $fuzzy$
BEGIN
  BEGIN
    CREATE EXTENSION IF NOT EXISTS pg_trgm;
    CREATE EXTENSION IF NOT EXISTS fuzzystrmatch;
  EXCEPTION WHEN insufficient_privilege OR undefined_file THEN
    RAISE NOTICE 'pg_trgm/fuzzystrmatch unavailable — merge proposals disabled, everything else works';
  END;

  IF lac_fuzzy_available() THEN
    EXECUTE 'CREATE INDEX IF NOT EXISTS lac_subjects_trgm_idx
               ON lac_subjects USING GIN (norm gin_trgm_ops)';
    EXECUTE $v$
      CREATE OR REPLACE VIEW lac_v_merge_candidates AS
      SELECT a.id AS keep_id, a.name AS keep_name,
             b.id AS merge_id, b.name AS merge_name, a.kind,
             round(similarity(a.norm, b.norm)::numeric, 3) AS similarity,
             levenshtein(a.norm, b.norm) AS edits
      FROM lac_subjects a
      JOIN lac_subjects b
        ON b.kind = a.kind AND b.id > a.id
       AND a.merged_into IS NULL AND b.merged_into IS NULL
       AND a.norm % b.norm
      WHERE similarity(a.norm, b.norm) >= 0.55 AND a.norm <> b.norm
    $v$;
  ELSE
    -- Same columns, no rows. Downstream SQL must not need to know.
    EXECUTE $v$
      CREATE OR REPLACE VIEW lac_v_merge_candidates AS
      SELECT s.id AS keep_id, s.name AS keep_name,
             s.id AS merge_id, s.name AS merge_name, s.kind,
             0::numeric AS similarity, 0::int AS edits
      FROM lac_subjects s WHERE false
    $v$;
  END IF;
END
$fuzzy$;

COMMENT ON VIEW lac_v_merge_candidates IS
  'Probably-the-same subjects. Proposals only — merging is always a decision.';

-- ── the suggestion engine ────────────────────────────────────────────────────
-- The whole point: turn the shape of the archive into a list of things to do.
-- Every row is designed to become a task, which is why it carries a priority
-- and a ready-made title.
CREATE OR REPLACE VIEW lac_v_suggestions AS
-- 1. The hole in a timeline.
SELECT 'timeline_gap'::text AS kind,
       g.name               AS about,
       format('No document for %s in %s, though %s–%s is otherwise covered',
              g.name, g.missing_year, g.from_yr, g.to_yr) AS detail,
       format('Find %s material for %s', g.name, g.missing_year) AS title,
       CASE WHEN g.years_held >= 4 THEN 2 ELSE 3 END AS priority,
       g.subject_id AS subject_id,
       -- A stable identity for this suggestion, so a task filed from it can be
       -- matched back to it later — and withdrawn when it stops being true.
       format('timeline_gap:%s:%s', g.subject_id, g.missing_year) AS key
FROM lac_v_timeline_gaps g

UNION ALL
-- 2. A claim resting on one source. Corroboration is the whole reason to
--    federate, so an uncorroborated hotspot is a research lead.
SELECT 'single_source',
       h.name,
       format('%s appears in %s document(s) but from only one source', h.name, h.documents),
       format('Corroborate %s from a second source', h.name),
       CASE WHEN h.documents >= 3 THEN 2 ELSE 4 END,
       h.id,
       format('single_source:%s', h.id)
FROM lac_v_hotspots h
WHERE h.sources <= 1 AND h.documents >= 2

UNION ALL
-- 3. Two names that are probably one thing.
SELECT 'possible_duplicate',
       c.keep_name,
       format('"%s" and "%s" differ by %s edit(s) — same %s?',
              c.keep_name, c.merge_name, c.edits, c.kind),
       format('Decide whether "%s" and "%s" are the same', c.keep_name, c.merge_name),
       3,
       c.keep_id,
       format('possible_duplicate:%s:%s', c.keep_id, c.merge_id)
FROM lac_v_merge_candidates c

UNION ALL
-- 4. Bytes nobody has read. Unread material is the cheapest possible lead.
SELECT 'unread',
       COALESCE(d.title, left(d.hash, 12)),
       format('%s has never been extracted', COALESCE(d.title, left(d.hash,12))),
       format('Extract and read %s', COALESCE(d.title, left(d.hash,12))),
       4,
       NULL::integer,
       format('unread:%s', d.hash)
FROM lac_docs d
WHERE NOT EXISTS (SELECT 1 FROM lac_doc_text t WHERE t.doc_hash = d.hash)

UNION ALL
-- 5. A document with no date cannot enter any timeline, so it is invisible to
--    every question above. Dating it unlocks more than reading it.
SELECT 'undated',
       COALESCE(d.title, left(d.hash, 12)),
       format('%s has no date from any source', COALESCE(d.title, left(d.hash,12))),
       format('Establish a date for %s', COALESCE(d.title, left(d.hash,12))),
       3,
       NULL::integer,
       format('undated:%s', d.hash)
FROM lac_docs d
JOIN lac_v_doc_when w ON w.hash = d.hash
WHERE w.when_date IS NULL
  AND EXISTS (SELECT 1 FROM lac_doc_text t WHERE t.doc_hash = d.hash)

UNION ALL
-- 6. Something named once and never connected to anything. Either a dead end
--    or the loose thread nobody pulled.
SELECT 'isolated',
       h.name,
       format('%s is named in the archive but connected to nothing else', h.name),
       format('Place %s in context', h.name),
       4,
       h.id,
       format('isolated:%s', h.id)
FROM lac_v_hotspots h
WHERE h.connections = 0 AND h.documents >= 1;

COMMENT ON VIEW lac_v_suggestions IS
  'What to do next, derived from the shape of the archive. Feeds lac web suggest --dispatch.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_subject_links TO lac_member';
    EXECUTE 'GRANT SELECT ON lac_v_doc_when, lac_v_hotspots, lac_v_subject_years,
             lac_v_timeline_gaps, lac_v_merge_candidates, lac_v_suggestions TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_subject_links TO lac';
    EXECUTE 'GRANT SELECT ON lac_v_doc_when, lac_v_hotspots, lac_v_subject_years,
             lac_v_timeline_gaps, lac_v_merge_candidates, lac_v_suggestions TO lac';
  END IF;
END
$g$;

COMMIT;
