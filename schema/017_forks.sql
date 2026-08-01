-- Lacunari — goal forks. Apply after 016_locks.sql.
--
-- ── The instinct that was right, on the wrong noun ───────────────────────────
-- "Let me try this without committing to it" is a real and constant need, and
-- it is why people reach for a git branch. Branching the CONTENT would have
-- meant adopting merge-conflict semantics and losing the property that makes
-- merges here impossible to conflict — so that was refused.
--
-- But the need was never really about the files. It is about the PLAN. You do
-- not want two versions of auth.py; you want to know whether decomposing this
-- objective a different way produces better work, and to throw the loser away
-- without ceremony.
--
-- A goal is already a tree of work with a budget and success criteria. Forking
-- one is therefore cheap and needs no new concepts: same objective, same
-- criteria, everything learned so far, a different decomposition.
--
-- ── Findings are inherited; tasks are not ────────────────────────────────────
-- This is the whole design decision.
--
-- Copying the task tree would make a fork "carry on separately", which is just
-- two teams doing the same work. Copying nothing would make it start ignorant,
-- re-asking every question the parent already answered.
--
-- So knowledge flows down the lineage and work does not. The fork plans from
-- scratch WITH the parent's findings in hand, which is exactly the position a
-- second team should be in: same evidence, free to disagree about the approach.

SET client_min_messages = warning;

BEGIN;

ALTER TABLE lac_goals ADD COLUMN IF NOT EXISTS forked_from integer
  REFERENCES lac_goals(id) ON DELETE SET NULL;
ALTER TABLE lac_goals ADD COLUMN IF NOT EXISTS fork_note text;
CREATE INDEX IF NOT EXISTS lac_goals_forked_idx ON lac_goals (forked_from)
  WHERE forked_from IS NOT NULL;

-- ── the lineage a fork can see ───────────────────────────────────────────────
-- A goal and every goal it descends from. Used to gather findings, so a fork
-- three levels deep still knows what the original established.
CREATE OR REPLACE FUNCTION lac_goal_lineage(gid integer)
RETURNS TABLE (id integer, depth integer)
LANGUAGE sql STABLE AS $$
  WITH RECURSIVE up(id, forked_from, depth) AS (
    SELECT g.id, g.forked_from, 0 FROM lac_goals g WHERE g.id = gid
    UNION ALL
    SELECT p.id, p.forked_from, u.depth + 1
      FROM up u JOIN lac_goals p ON p.id = u.forked_from
     -- A cycle is impossible through the fork command, but a hand-edited row
     -- should not be able to hang every query that touches this goal.
     WHERE u.depth < 32
  )
  SELECT up.id, up.depth FROM up
$$;

COMMENT ON FUNCTION lac_goal_lineage(integer) IS
  'A goal and every goal it was forked from, nearest first.';

-- ── forking ──────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION lac_goal_fork(src integer, new_title text,
                                           who text DEFAULT NULL,
                                           note text DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $fn$
DECLARE nid integer; rt integer;
BEGIN
  INSERT INTO lac_goals (title, statement, criteria, max_depth, budget_micros,
                           created_by, state, forked_from, fork_note)
  SELECT new_title, g.statement, g.criteria, g.max_depth, g.budget_micros,
         who, 'open', g.id, note
    FROM lac_goals g WHERE g.id = src
  RETURNING id INTO nid;

  IF nid IS NULL THEN
    RAISE EXCEPTION 'no such goal: %', src;
  END IF;

  -- A root task, exactly as `lac goal add` makes one, so every existing
  -- mechanism — trees, budgets, rollups, the reaper — applies with no special
  -- case for forks.
  INSERT INTO lac_tasks (title, detail, lane_tag, priority, raised_by, state, goal_id)
  VALUES (new_title,
          'Forked from goal #' || src::text ||
          CASE WHEN note IS NULL THEN '' ELSE E'\n\n' || note END,
          'research', 2, who, 'open', nid)
  RETURNING id INTO rt;

  UPDATE lac_goals SET root_task_id = rt WHERE id = nid;
  RETURN nid;
END
$fn$;

COMMENT ON FUNCTION lac_goal_fork(integer, text, text, text) IS
  'A second attempt at the same objective: same criteria, inherited findings, no inherited tasks.';

-- ── everything this goal is entitled to know ─────────────────────────────────
-- Findings from the goal AND its ancestors. A fork that could not see what the
-- original established would re-ask every question it already answered, which
-- is the failure this exists to avoid.
CREATE OR REPLACE VIEW lac_v_goal_knowledge AS
SELECT g.id                AS goal_id,
       f.id                AS finding_id,
       f.summary,
       f.detail,
       f.confidence,
       f.by_whom,
       f.at,
       (f.goal_id <> g.id) AS inherited,
       l.depth             AS from_generations_back
FROM lac_goals g
CROSS JOIN LATERAL lac_goal_lineage(g.id) l
JOIN lac_findings f ON f.goal_id = l.id;

COMMENT ON VIEW lac_v_goal_knowledge IS
  'Findings a goal can see: its own, plus everything its ancestors established.';

-- ── which attempt is doing better ────────────────────────────────────────────
-- The reason to fork at all is to be able to answer this. Deliberately reports
-- what is MEASURABLE — work done, spend, findings, how deep it had to go — and
-- not a verdict, because "better" depends on criteria no query can weigh.
CREATE OR REPLACE VIEW lac_v_goal_attempts AS
SELECT COALESCE(g.forked_from, g.id)                        AS original,
       g.id,
       g.title,
       g.state,
       (g.forked_from IS NOT NULL)                          AS is_fork,
       COALESCE(g.fork_note, '')                            AS approach,
       (SELECT count(*) FROM lac_tasks t WHERE t.goal_id = g.id)                      AS tasks,
       (SELECT count(*) FROM lac_tasks t WHERE t.goal_id = g.id AND t.state='done')   AS done,
       (SELECT count(*) FROM lac_tasks t WHERE t.goal_id = g.id AND t.state='blocked') AS blocked,
       (SELECT count(*) FROM lac_findings f WHERE f.goal_id = g.id)                   AS findings,
       (SELECT COALESCE(max(cardinality(t.tree_path)),0) FROM lac_tasks t WHERE t.goal_id = g.id) AS depth_reached,
       COALESCE((SELECT sum(c.cost_micros) FROM lac_costs c
                   JOIN lac_tasks ct ON ct.id = c.task_id
                  WHERE ct.goal_id = g.id), 0)              AS spent_micros,
       COALESCE((SELECT sum(c.minutes) FROM lac_costs c
                   JOIN lac_tasks ct ON ct.id = c.task_id
                  WHERE ct.goal_id = g.id), 0)              AS human_minutes,
       g.created_at
FROM lac_goals g;

COMMENT ON VIEW lac_v_goal_attempts IS
  'Competing attempts at one objective, side by side. Evidence, never a verdict.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_goal_knowledge, lac_v_goal_attempts TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_goal_knowledge, lac_v_goal_attempts TO lac';
  END IF;
END
$g$;

COMMIT;
