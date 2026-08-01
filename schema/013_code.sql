-- Lacunari — the code corpus. Apply after 012_goals.sql.
--
-- ── Why this exists ──────────────────────────────────────────────────────────
-- Pointing a goal at this repo produced "Corroborate Model Tier from a second
-- source". That is not a bug in the planner; it is the planner correctly
-- applying RESEARCH heuristics — timeline gaps, corroboration, single-source
-- claims — to a corpus that has no timeline and only ever has one source.
--
-- A codebase has its own shape of missing. Nothing here is new machinery: the
-- facets were already extracted (code.symbol, code.import, code.language,
-- code.lines). What was missing is the reading of them.
--
--   a symbol defined once and referenced nowhere       — dead, or an untested seam
--   a file no other file ever names                    — orphaned
--   a module nothing documents                         — undocumented
--   a file whose symbols appear in no test             — uncovered
--
-- Those are the code equivalents of a hole in 1943, and they become tasks the
-- same way.
--
-- ── The honest limits, stated up front ───────────────────────────────────────
-- "Referenced" here means the symbol's text appears in another indexed file.
-- That is a grep, not a compiler. It will miss dynamic dispatch and it will
-- count a mention in a comment. It is deliberately not a language server:
-- Lacunari indexes 7 languages in this repo alone and cannot host a toolchain
-- for each. What it can do is point a human or an agent at the twelve files
-- worth looking at, which is the whole job.
--
-- Every view below therefore reports EVIDENCE (counts, filenames), never a
-- verdict, for the same reason an edge means "named in the same document" and
-- nothing more.

SET client_min_messages = warning;

BEGIN;

-- ── how one file names another ───────────────────────────────────────────────
-- Matching on the full filename looked obvious and was wrong: `test_engine.py`
-- imports `from engine import claim_task` — the module name, not `engine.py`.
-- The same is true of every JS `require('./engine')` and every Go package. So
-- references are matched on the STEM, and on a word boundary, because a bare
-- LIKE '%engine%' also matches "engineering".
CREATE OR REPLACE FUNCTION lac_stem(fname text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
  SELECT regexp_replace(regexp_replace(fname, '^.*/', ''), '\.[^.]+$', '')
$$;

-- A filename may contain regex metacharacters, so it has to be quoted before it
-- can be used as a pattern.
CREATE OR REPLACE FUNCTION lac_names(body text, fname text) RETURNS boolean
LANGUAGE sql IMMUTABLE AS $$
  SELECT body ~* ('\m' || regexp_replace(lac_stem(fname), '([.^$*+?()\[\]{}|\\-])', '\\\1', 'g') || '\M')
$$;

COMMENT ON FUNCTION lac_names(text, text) IS
  'Does this text reference that file, by module stem, on a word boundary?';

-- ── one row per source file, with what we know about it ──────────────────────
CREATE OR REPLACE VIEW lac_v_code_files AS
SELECT d.hash,
       COALESCE(d.title, left(d.hash, 12))                       AS file,
       (SELECT f.value FROM lac_doc_facets f
         WHERE f.doc_hash = d.hash AND f.key = 'code.language' LIMIT 1)      AS language,
       (SELECT f.value_num::int FROM lac_doc_facets f
         WHERE f.doc_hash = d.hash AND f.key = 'code.lines' LIMIT 1)         AS lines,
       (SELECT count(*) FROM lac_doc_facets f
         WHERE f.doc_hash = d.hash AND f.key = 'code.symbol')                AS symbols,
       (SELECT count(*) FROM lac_doc_facets f
         WHERE f.doc_hash = d.hash AND f.key = 'code.import')                AS imports,
       -- A file is "named" if any OTHER document mentions its filename. An
       -- unnamed file is not necessarily dead — it may be an entry point — so
       -- this is reported, not judged.
       (SELECT count(*) FROM lac_doc_text t
         WHERE t.doc_hash <> d.hash
           AND lac_names(t.body, COALESCE(d.title,'')))                    AS named_by
FROM lac_docs d
WHERE EXISTS (SELECT 1 FROM lac_doc_facets f
               WHERE f.doc_hash = d.hash AND f.key = 'code.language'
                 -- The code extractor tags README.md as `markdown` and a plain
                 -- .txt as `text`, which is right for indexing and wrong here:
                 -- it produced "Add coverage for README.md". Prose is what
                 -- documents the code, not a module that needs documenting.
                 AND f.value NOT IN ('markdown', 'text', 'unknown'));

COMMENT ON VIEW lac_v_code_files IS
  'Every indexed source file: language, size, symbol counts, and who names it.';

-- ── symbols defined once and referenced nowhere ──────────────────────────────
-- The single most useful query on a codebase you have just inherited.
CREATE OR REPLACE VIEW lac_v_orphan_symbols AS
WITH defs AS (
  SELECT f.value AS symbol, f.doc_hash,
         COALESCE(d.title, left(d.hash,12)) AS file
    FROM lac_doc_facets f
    JOIN lac_docs d ON d.hash = f.doc_hash
   WHERE f.key = 'code.symbol'
     -- Very short names produce noise: a two-character symbol matches
     -- everywhere and tells you nothing.
     AND length(f.value) >= 4
)
SELECT defs.symbol,
       defs.file,
       defs.doc_hash,
       (SELECT count(*) FROM lac_doc_text t
         WHERE t.doc_hash <> defs.doc_hash
           AND t.body ILIKE '%' || defs.symbol || '%')  AS referenced_in
FROM defs;

COMMENT ON VIEW lac_v_orphan_symbols IS
  'Per defined symbol, how many OTHER files mention it. Zero is a lead, not a verdict — this is a grep, not a compiler.';

-- ── what a codebase is missing ───────────────────────────────────────────────
CREATE OR REPLACE VIEW lac_v_code_gaps AS
SELECT
  (SELECT count(*) FROM lac_v_code_files WHERE named_by = 0)               AS files_nothing_names,
  (SELECT count(*) FROM lac_v_orphan_symbols WHERE referenced_in = 0)      AS symbols_nothing_uses,
  (SELECT count(*) FROM lac_v_code_files c
    WHERE NOT EXISTS (SELECT 1 FROM lac_docs d2
                       JOIN lac_doc_text t2 ON t2.doc_hash = d2.hash
                      WHERE d2.title ILIKE '%.md'
                        AND lac_names(t2.body, c.file)))                   AS files_no_doc_mentions,
  (SELECT count(*) FROM lac_v_code_files c
    WHERE NOT EXISTS (SELECT 1 FROM lac_docs d3
                      WHERE (d3.title ILIKE 'test%' OR d3.title ILIKE '%test%'
                             OR d3.title ILIKE '%spec%')
                        AND EXISTS (SELECT 1 FROM lac_doc_text t3
                                     WHERE t3.doc_hash = d3.hash
                                       AND lac_names(t3.body, c.file))))   AS files_no_test_mentions,
  (SELECT count(DISTINCT language) FROM lac_v_code_files WHERE language IS NOT NULL) AS languages,
  (SELECT count(*) FROM lac_v_code_files)                                  AS files,
  (SELECT COALESCE(sum(lines), 0) FROM lac_v_code_files)                   AS total_lines;

COMMENT ON VIEW lac_v_code_gaps IS
  'The shape of what is missing in a code corpus, as lac_v_gaps is for a document corpus.';

-- ── code suggestions ─────────────────────────────────────────────────────────
-- Same contract as lac_v_suggestions: a kind, a priority, and a title that is
-- already a task. Kept SEPARATE rather than merged into that view, because a
-- research archive should never be told to go and write unit tests, and a
-- codebase should never be told to corroborate a claim from a second archive.
-- `lac web suggest` unions them only when the corpus actually contains code.
CREATE OR REPLACE VIEW lac_v_code_suggestions AS
SELECT 'undocumented'::text AS kind,
       c.file               AS about,
       format('%s (%s, %s lines) is mentioned in no .md file', c.file, c.language, c.lines) AS detail,
       format('Document %s', c.file) AS title,
       CASE WHEN c.lines > 200 THEN 2 ELSE 4 END AS priority,
       format('undocumented:%s', c.hash) AS key
FROM lac_v_code_files c
WHERE NOT EXISTS (SELECT 1 FROM lac_docs d
                   JOIN lac_doc_text t ON t.doc_hash = d.hash
                  WHERE d.title ILIKE '%.md' AND lac_names(t.body, c.file))

UNION ALL
SELECT 'untested',
       c.file,
       format('No test or spec file mentions %s (%s lines)', c.file, c.lines),
       format('Add coverage for %s', c.file),
       CASE WHEN c.lines > 200 THEN 2 ELSE 3 END,
       format('untested:%s', c.hash)
FROM lac_v_code_files c
WHERE NOT EXISTS (SELECT 1 FROM lac_docs d
                  WHERE (d.title ILIKE 'test%' OR d.title ILIKE '%test%' OR d.title ILIKE '%spec%')
                    AND EXISTS (SELECT 1 FROM lac_doc_text t
                                 WHERE t.doc_hash = d.hash AND lac_names(t.body, c.file)))

UNION ALL
SELECT 'unused_symbol',
       o.symbol,
       format('%s is defined in %s and mentioned in no other file', o.symbol, o.file),
       format('Determine whether %s is still needed', o.symbol),
       4,
       format('unused_symbol:%s:%s', o.doc_hash, o.symbol)
FROM lac_v_orphan_symbols o
WHERE o.referenced_in = 0

UNION ALL
SELECT 'orphan_file',
       c.file,
       format('Nothing in the corpus names %s — entry point, or dead?', c.file),
       format('Establish whether %s is reachable', c.file),
       3,
       format('orphan_file:%s', c.hash)
FROM lac_v_code_files c
WHERE c.named_by = 0

UNION ALL
-- Not a style rule. A file far larger than its neighbours is where the next
-- person will get lost, and it is measurable rather than a matter of taste.
SELECT 'oversized',
       c.file,
       format('%s is %s lines — %sx the median for this corpus', c.file, c.lines,
              -- percentile_cont returns double precision, and there is no
              -- round(double, int) — the cast is not cosmetic.
              round(c.lines::numeric / GREATEST((SELECT percentile_cont(0.5)
                       WITHIN GROUP (ORDER BY lines) FROM lac_v_code_files
                      WHERE lines IS NOT NULL)::numeric, 1), 1)),
       format('Consider splitting %s', c.file),
       4,
       format('oversized:%s', c.hash)
FROM lac_v_code_files c
WHERE c.lines > 3 * GREATEST((SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY lines)
                                FROM lac_v_code_files WHERE lines IS NOT NULL)::numeric, 1)
  AND c.lines > 300;

COMMENT ON VIEW lac_v_code_suggestions IS
  'What to do next in a code corpus. Deliberately separate from lac_v_suggestions.';

-- ── one list, whatever the corpus is ─────────────────────────────────────────
-- The CLI should not have to ask what kind of archive this is. A corpus with no
-- code contributes no code suggestions here, and a corpus with no subjects
-- contributes no research ones — so a pure repository never sees "corroborate
-- from a second source" and a pure archive never sees "add coverage".
CREATE OR REPLACE VIEW lac_v_all_suggestions AS
SELECT kind, about, detail, title, priority, subject_id, key FROM lac_v_suggestions
UNION ALL
SELECT kind, about, detail, title, priority, NULL::integer, key FROM lac_v_code_suggestions;

COMMENT ON VIEW lac_v_all_suggestions IS
  'Research and code suggestions in one list. Each side is empty when the corpus is the other kind.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_all_suggestions TO lac_member';
    EXECUTE 'GRANT SELECT ON lac_v_code_files, lac_v_orphan_symbols,
             lac_v_code_gaps, lac_v_code_suggestions TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_code_files, lac_v_orphan_symbols,
             lac_v_code_gaps, lac_v_code_suggestions TO lac';
  END IF;
END
$g$;

COMMIT;
