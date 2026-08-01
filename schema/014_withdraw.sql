-- Lacunari — withdrawal. Apply after 013_code.sql.
--
-- ── The bug this closes ──────────────────────────────────────────────────────
-- The research planner was fixed so it stops proposing "Corroborate Model Tier
-- from a second source" against a codebase. Six such tasks were already on the
-- live board, and the fix did nothing about them: correcting a generator does
-- not retract what it has already emitted. They had to be withdrawn by hand.
--
-- That is a permanent problem, not a one-off. A suggestion is a statement about
-- the CURRENT shape of the corpus — "no document covers 1943", "this file is in
-- no .md". The moment somebody ingests the 1943 register or writes the doc, the
-- statement stops being true. The task does not notice. Run
-- `lac web suggest --dispatch` nightly and the board fills with work that was
-- already done, which is exactly how a board stops being read.
--
-- ── The rule the reconciler already established ──────────────────────────────
-- 004_reconcile emits work on drift and WITHDRAWS it on repair. Suggestions
-- were the one generator that only ever emitted. This gives them the other half.
--
-- ── Withdrawal is narrow on purpose ──────────────────────────────────────────
-- Only a task that is still `open`, still unclaimed, and was filed by the
-- suggester is ever withdrawn. Once somebody has claimed it, it is theirs: a
-- queue that yanks work out from under a worker because a view changed is worse
-- than a stale row. And a withdrawn task is marked `done` with a reason, never
-- deleted — the board should be able to show why it went away.

SET client_min_messages = warning;

BEGIN;

-- The identity of the suggestion a task came from. NULL for every task a human
-- or an agent filed, which is what keeps withdrawal away from real work.
ALTER TABLE lac_tasks ADD COLUMN IF NOT EXISTS suggestion_key text;
CREATE INDEX IF NOT EXISTS lac_tasks_suggestion_idx
  ON lac_tasks (suggestion_key) WHERE suggestion_key IS NOT NULL;

-- ── withdraw what is no longer suggested ─────────────────────────────────────
CREATE OR REPLACE FUNCTION lac_withdraw_suggestions(who text DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $fn$
DECLARE n integer;
BEGIN
  WITH gone AS (
    UPDATE lac_tasks t
       SET state    = 'done',
           done_at  = now(),
           result   = 'withdrawn: no longer suggested (the corpus changed)'
     WHERE t.suggestion_key IS NOT NULL
       -- Untouched work only. Anything claimed belongs to whoever claimed it.
       AND t.state = 'open'
       AND t.owner IS NULL
       AND NOT EXISTS (SELECT 1 FROM lac_v_all_suggestions s
                        WHERE s.key = t.suggestion_key)
    RETURNING 1
  )
  SELECT count(*) INTO n FROM gone;
  RETURN n;
END
$fn$;

COMMENT ON FUNCTION lac_withdraw_suggestions(text) IS
  'Close open, unclaimed suggester-filed tasks whose suggestion is no longer true.';

-- ── what the suggester has on the board right now ────────────────────────────
CREATE OR REPLACE VIEW lac_v_suggested_work AS
SELECT t.id,
       t.title,
       t.state,
       t.owner,
       t.priority,
       t.suggestion_key,
       (EXISTS (SELECT 1 FROM lac_v_all_suggestions s
                 WHERE s.key = t.suggestion_key)) AS still_suggested,
       t.created_at
FROM lac_tasks t
WHERE t.suggestion_key IS NOT NULL;

COMMENT ON VIEW lac_v_suggested_work IS
  'Tasks filed from suggestions, and whether the suggestion still holds.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_suggested_work TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_suggested_work TO lac';
  END IF;
END
$g$;

COMMIT;
