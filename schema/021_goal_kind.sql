-- Lacunari — goal kind. Apply after 013_code.sql.
--
-- ── Why this exists ──────────────────────────────────────────────────────────
-- 013_code.sql already lets a planner infer "this is a codebase, not an
-- archive" from what has actually been indexed — lac_v_code_suggestions is
-- empty for a document corpus and lac_v_suggestions is empty for a repository,
-- so the CLI never has to ask which one it's looking at.
--
-- That inference needs a corpus to read. A goal filed the moment a project
-- starts — nothing ingested, nothing indexed yet — has no shape to infer from:
-- an empty code corpus and an empty document corpus look identical. Pointing a
-- goal at "GoldenEye 007 native tvOS port to 100%" before any code extraction
-- has run produced the research skeleton (scope, gather sources, extract and
-- index, corroborate, synthesise) for exactly this reason — there was nothing
-- yet to detect a codebase from.
--
-- `kind` is the escape hatch for that cold-start case specifically. It is not
-- a replacement for corpus-shape inference, which still runs first wherever it
-- has something to say — see planners/offline, which only falls back to a
-- kind-shaped skeleton once the archive itself has nothing to propose.
SET client_min_messages = warning;

BEGIN;

ALTER TABLE lac_goals ADD COLUMN IF NOT EXISTS kind text NOT NULL DEFAULT 'research';

DO $c$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'lac_goals_kind_check') THEN
    ALTER TABLE lac_goals ADD CONSTRAINT lac_goals_kind_check
      CHECK (kind IN ('research','software','ops'));
  END IF;
END
$c$;

COMMIT;
