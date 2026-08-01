-- Lacunari — human time as a first-class cost. Apply after 004_reconcile.sql.
--
-- Model spend is the cheap half of a project. The expensive half is people, and
-- a budget that only counts API calls tells a project manager almost nothing.
--
-- Effort is recorded in the same table as money, so one query answers "what did
-- this department actually cost" in both currencies, and a budget can cap
-- either — or both, independently.

SET client_min_messages = warning;

BEGIN;

-- Minutes, alongside the dollars already there. numeric, not integer: people
-- log 7.5 minutes, and rounding every entry compounds badly across a quarter.
ALTER TABLE lac_costs ADD COLUMN IF NOT EXISTS minutes    numeric(10,2) NOT NULL DEFAULT 0;
ALTER TABLE lac_costs ADD COLUMN IF NOT EXISTS is_human   boolean       NOT NULL DEFAULT false;
ALTER TABLE lac_costs ADD COLUMN IF NOT EXISTS rate_micros bigint;   -- optional $/hour for this person

-- A budget can now cap money, time, or both. NULL means "not capped on that axis".
ALTER TABLE lac_budgets ALTER COLUMN daily_micros DROP NOT NULL;
ALTER TABLE lac_budgets ADD COLUMN IF NOT EXISTS daily_minutes numeric(10,2);

DO $c$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'lac_budgets_something_capped') THEN
    ALTER TABLE lac_budgets ADD CONSTRAINT lac_budgets_something_capped
      CHECK (daily_micros IS NOT NULL OR daily_minutes IS NOT NULL);
  END IF;
END
$c$;

CREATE INDEX IF NOT EXISTS lac_costs_human_idx ON lac_costs (is_human, at DESC);

-- Minutes spent today against a scope, mirroring lac_spent_today for money.
CREATE OR REPLACE FUNCTION lac_minutes_today(scope text) RETURNS numeric
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(SUM(c.minutes), 0)::numeric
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

-- A scope is blocked if EITHER ceiling is reached. Whichever runs out first
-- stops the work, which is what a real budget does.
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
       AND ( (b.daily_micros  IS NOT NULL AND lac_spent_today(b.scope)   >= b.daily_micros)
          OR (b.daily_minutes IS NOT NULL AND lac_minutes_today(b.scope) >= b.daily_minutes) )
  )
$$;

-- The OUT columns change here, and CREATE OR REPLACE cannot alter a function's
-- return type. Dropped explicitly so this file stays re-runnable.
DROP FUNCTION IF EXISTS lac_budget_exceeded(text, text);
CREATE FUNCTION lac_budget_exceeded(agent text, lane text)
RETURNS TABLE (scope text, spent_micros bigint, limit_micros bigint,
               spent_minutes numeric, limit_minutes numeric)
LANGUAGE sql STABLE AS $$
  SELECT b.scope, lac_spent_today(b.scope), b.daily_micros,
         lac_minutes_today(b.scope), b.daily_minutes
    FROM lac_budgets b
   WHERE b.scope IN ('global', 'lane:' || lane, 'agent:' || agent)
     AND ( (b.daily_micros  IS NOT NULL AND lac_spent_today(b.scope)   >= b.daily_micros)
        OR (b.daily_minutes IS NOT NULL AND lac_minutes_today(b.scope) >= b.daily_minutes) )
$$;

-- The number a project manager actually wants: total cost of a thing, with
-- human time valued at whatever rate was recorded for it.
CREATE OR REPLACE VIEW lac_v_cost AS
SELECT
  c.task_id,
  t.title,
  t.lane_tag                                    AS lane,
  t.parent_id,
  c.agent,
  c.is_human,
  sum(c.minutes)                                AS minutes,
  round(sum(c.cost_micros)/1000000.0, 4)        AS model_cost,
  round(sum(c.minutes / 60.0
            * COALESCE(c.rate_micros, 0)/1000000.0), 2) AS labour_cost,
  round(sum(c.cost_micros)/1000000.0
        + sum(c.minutes / 60.0 * COALESCE(c.rate_micros, 0)/1000000.0), 2) AS total_cost,
  min(c.at)                                     AS first_charge,
  max(c.at)                                     AS last_charge
FROM lac_costs c
LEFT JOIN lac_tasks t ON t.id = c.task_id
GROUP BY c.task_id, t.title, t.lane_tag, t.parent_id, c.agent, c.is_human;

COMMENT ON VIEW lac_v_cost IS 'Per task and worker: model spend, human minutes, and the two combined.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_cost TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_cost TO lac';
  END IF;
END
$g$;

COMMIT;
