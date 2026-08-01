-- Lacunari — scale and hierarchy. Idempotent; apply after 002_fleet.sql.
--
--   psql "$LAC_DSN" -f schema/003_scale.sql
--
-- Two changes that decide whether this holds a real project:
--
--   deps_unmet   the claim path stops calling a function per candidate row
--   parent_id    containment, as distinct from sequencing
--
-- ── Why deps_unmet exists ────────────────────────────────────────────────────
-- Claiming used to filter with lac_deps_met(id), evaluated per row as the
-- index was walked. Measured on 50,000 tasks in one gated chain: 5,555 rows
-- filtered and 49,562 buffer hits to claim ONE task, ~66ms. Two hundred workers
-- polling that is a self-inflicted outage.
--
-- The count is maintained by trigger instead, so claiming is an index scan over
-- rows that are actually ready. Same answer, no per-row function.
--
-- ── Why parent_id exists ─────────────────────────────────────────────────────
-- depends_on says "after". It cannot say "part of". A department is a subtree:
-- it needs roll-up (how far along, what has it cost), ownership, and a budget.
-- tree_path stores the materialised ancestor list so a subtree query is one
-- indexed lookup rather than a recursive walk per row.

SET client_min_messages = warning;

BEGIN;

-- ── dependency counter ───────────────────────────────────────────────────────
ALTER TABLE lac_tasks ADD COLUMN IF NOT EXISTS deps_unmet integer NOT NULL DEFAULT 0;

CREATE OR REPLACE FUNCTION lac_count_unmet(deps integer[]) RETURNS integer
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(count(*), 0)::int
    FROM unnest(COALESCE(deps, '{}')) AS d(id)
    JOIN lac_tasks t ON t.id = d.id
   WHERE t.state <> 'done'
$$;

-- Recompute for a row whose own dependency list changed.
CREATE OR REPLACE FUNCTION lac_deps_self() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  NEW.deps_unmet := lac_count_unmet(NEW.depends_on);
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_tasks_deps_self ON lac_tasks;
CREATE TRIGGER lac_tasks_deps_self
  BEFORE INSERT OR UPDATE OF depends_on ON lac_tasks
  FOR EACH ROW EXECUTE FUNCTION lac_deps_self();

-- When a task finishes (or stops being finished), every task waiting on it
-- changes. Only fires on a real transition in or out of 'done', so ordinary
-- heartbeats and claims cost nothing.
CREATE OR REPLACE FUNCTION lac_deps_cascade() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  IF (OLD.state = 'done') <> (NEW.state = 'done') THEN
    UPDATE lac_tasks t
       SET deps_unmet = lac_count_unmet(t.depends_on)
     WHERE NEW.id = ANY(t.depends_on);
  END IF;
  RETURN NULL;
END
$fn$;

DROP TRIGGER IF EXISTS lac_tasks_deps_cascade ON lac_tasks;
CREATE TRIGGER lac_tasks_deps_cascade
  AFTER UPDATE OF state ON lac_tasks
  FOR EACH ROW EXECUTE FUNCTION lac_deps_cascade();

-- Backfill, and index the ready set. The partial index is the point: it only
-- contains rows that can actually be claimed.
UPDATE lac_tasks SET deps_unmet = lac_count_unmet(depends_on)
 WHERE deps_unmet IS DISTINCT FROM lac_count_unmet(depends_on);

CREATE INDEX IF NOT EXISTS lac_tasks_ready_idx
  ON lac_tasks (lane_tag, priority, created_at)
  WHERE state = 'open' AND deps_unmet = 0;

-- ── hierarchy ────────────────────────────────────────────────────────────────
ALTER TABLE lac_tasks ADD COLUMN IF NOT EXISTS parent_id integer;
ALTER TABLE lac_tasks ADD COLUMN IF NOT EXISTS tree_path integer[] NOT NULL DEFAULT '{}';

DO $fk$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'lac_tasks_parent_fk') THEN
    ALTER TABLE lac_tasks
      ADD CONSTRAINT lac_tasks_parent_fk
      FOREIGN KEY (parent_id) REFERENCES lac_tasks(id) ON DELETE SET NULL;
  END IF;
END
$fk$;

-- tree_path is every ancestor, root first. Maintained on write so that reading a
-- subtree is one indexed containment test rather than a recursive CTE per row.
CREATE OR REPLACE FUNCTION lac_set_tree_path() RETURNS trigger
LANGUAGE plpgsql AS $fn$
DECLARE
  ppath integer[];
BEGIN
  IF NEW.parent_id IS NULL THEN
    NEW.tree_path := '{}';
  ELSE
    IF NEW.parent_id = NEW.id THEN
      RAISE EXCEPTION 'task #% cannot be its own parent', NEW.id;
    END IF;
    SELECT tree_path INTO ppath FROM lac_tasks WHERE id = NEW.parent_id;
    IF ppath IS NULL THEN
      RAISE EXCEPTION 'parent task #% does not exist', NEW.parent_id;
    END IF;
    IF NEW.id = ANY(ppath) THEN
      RAISE EXCEPTION 'that parent would create a cycle through task #%', NEW.id;
    END IF;
    NEW.tree_path := ppath || NEW.parent_id;
  END IF;
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_tasks_tree_path ON lac_tasks;
CREATE TRIGGER lac_tasks_tree_path
  BEFORE INSERT OR UPDATE OF parent_id ON lac_tasks
  FOR EACH ROW EXECUTE FUNCTION lac_set_tree_path();

-- Re-parenting a node moves its whole subtree with it.
--
-- Row-level with a column list, NOT a statement trigger with a transition
-- table: Postgres rejects transition tables on triggers that name columns, and
-- without the column list this would fire on every heartbeat and claim. Moving
-- a node is rare, so recursing over its descendants here is the cheap side of
-- the trade.
CREATE OR REPLACE FUNCTION lac_repath_subtree() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  IF NEW.tree_path IS NOT DISTINCT FROM OLD.tree_path THEN
    RETURN NULL;
  END IF;
  WITH RECURSIVE sub AS (
    SELECT id, NEW.tree_path || NEW.id AS newpath
      FROM lac_tasks WHERE parent_id = NEW.id
    UNION ALL
    SELECT c.id, sub.newpath || c.parent_id
      FROM lac_tasks c JOIN sub ON c.parent_id = sub.id
  )
  UPDATE lac_tasks t SET tree_path = sub.newpath
    FROM sub WHERE t.id = sub.id AND t.tree_path IS DISTINCT FROM sub.newpath;
  RETURN NULL;
END
$fn$;

DROP TRIGGER IF EXISTS lac_tasks_repath ON lac_tasks;
CREATE TRIGGER lac_tasks_repath
  AFTER UPDATE OF parent_id ON lac_tasks
  FOR EACH ROW EXECUTE FUNCTION lac_repath_subtree();

CREATE INDEX IF NOT EXISTS lac_tasks_tree_path_idx ON lac_tasks USING GIN (tree_path);
CREATE INDEX IF NOT EXISTS lac_tasks_parent_idx    ON lac_tasks (parent_id);

-- ── claimability, now index-friendly ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION lac_claimable(task_id integer, agent text) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM lac_tasks t
     WHERE t.id = task_id
       AND t.state = 'open'
       AND t.deps_unmet = 0
       AND (t.requires = '{}' OR lac_caps_met(t.id, agent))
  )
$$;

-- ── subtree spend, so a department can have a ceiling ────────────────────────
CREATE OR REPLACE FUNCTION lac_spent_today(scope text) RETURNS bigint
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(SUM(c.cost_micros), 0)::bigint
    FROM lac_costs c
   WHERE c.at >= date_trunc('day', now())
     AND ( scope = 'global'
        OR (scope LIKE 'lane:%'  AND c.lane  = substring(scope from 6))
        OR (scope LIKE 'agent:%' AND c.agent = substring(scope from 7))
        OR (scope LIKE 'tree:%'  AND EXISTS (
              SELECT 1 FROM lac_tasks t
               WHERE t.id = c.task_id
                 AND (substring(scope from 6))::int = ANY(t.tree_path || t.id))) )
$$;

-- DROP first, not CREATE OR REPLACE. 005_effort widens this to include human
-- minutes, and Postgres refuses to REPLACE a function with a different return
-- shape — so on a RE-RUN of the installer this statement failed, the install
-- aborted mid-way, and the new CLIs were never symlinked. Idempotence has to
-- mean "safe in any order, any number of times", not "safe once".
DROP FUNCTION IF EXISTS lac_budget_exceeded(text, text);
CREATE FUNCTION lac_budget_exceeded(agent text, lane text)
RETURNS TABLE (scope text, spent_micros bigint, limit_micros bigint)
LANGUAGE sql STABLE AS $$
  SELECT b.scope, lac_spent_today(b.scope), b.daily_micros
    FROM lac_budgets b
   WHERE b.scope IN ('global', 'lane:' || lane, 'agent:' || agent)
     AND lac_spent_today(b.scope) >= b.daily_micros
$$;

-- Budgets that name a subtree have to be checked against the specific task, not
-- just the lane — a task's tree is a property of the row, not of its lane.
CREATE OR REPLACE FUNCTION lac_task_budget_blocked(task_id integer, agent text)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1
      FROM lac_budgets b, lac_tasks t
     WHERE t.id = task_id
       AND ( b.scope = 'global'
          OR b.scope = 'lane:'  || t.lane_tag
          OR b.scope = 'agent:' || agent
          OR (b.scope LIKE 'tree:%'
              AND (substring(b.scope from 6))::int = ANY(t.tree_path || t.id)) )
       AND lac_spent_today(b.scope) >= b.daily_micros
  )
$$;

COMMIT;

ANALYZE lac_tasks;
