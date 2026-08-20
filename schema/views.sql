-- Lacunari — the integration contract.
--
--   psql "$LAC_DSN" -f schema/views.sql
--
-- Apply schema/core.sql and schema/002_fleet.sql first; these views build on both.
--
-- These views are the surface a dashboard, an API, or a report should build on.
-- The tables underneath may gain columns or change shape; these will not change
-- meaning without a note in docs/INTEGRATING.md. Query them read-only.
--
-- Everything here is derived. Dropping and recreating the views is always safe.

SET client_min_messages = warning;

-- ── the board ────────────────────────────────────────────────────────────────
-- One row per live task, with the derived fields a UI would otherwise have to
-- recompute (age, staleness, whether it needs a human).
CREATE OR REPLACE VIEW lac_v_board AS
SELECT
  t.id,
  t.title,
  t.detail,
  t.state,
  t.lane_tag                                     AS lane,
  t.priority,
  t.owner,
  t.raised_by,
  t.blocker,
  t.result,
  t.created_at,
  t.claimed_at,
  t.heartbeat_at,
  t.done_at,
  (EXTRACT(EPOCH FROM (now() - t.created_at))/60)::int   AS age_minutes,
  CASE WHEN t.state = 'claimed'
       THEN (EXTRACT(EPOCH FROM (now() - COALESCE(t.heartbeat_at, t.claimed_at)))/60)::int
  END                                                     AS silent_minutes,
  -- A claim nobody has heartbeat in 20 minutes is about to be reaped.
  (t.state = 'claimed'
   AND COALESCE(t.heartbeat_at, t.claimed_at) < now() - interval '20 minutes') AS is_stale,
  -- What a human should look at: blocked, or high priority and going nowhere.
  (t.state = 'blocked'
   OR (t.state = 'open' AND t.priority <= 1
       AND t.created_at < now() - interval '30 minutes'))  AS needs_human,
  a.role                                          AS owner_role,
  a.owner_user                                    AS owner_human,
  -- Dependency state. Requires schema/002_fleet.sql, which install.sh always
  -- applies: a CASE guard does not help here because Postgres resolves function
  -- names when the view is CREATED, not when it is queried.
  lac_deps_pending(t.id)                                          AS waiting_on,
  NOT lac_deps_met(t.id)                                          AS is_gated
FROM lac_tasks t
LEFT JOIN lac_agents a ON a.agent_name = t.owner
WHERE t.state <> 'done'
   OR t.done_at > now() - interval '24 hours';   -- keep recent history visible

-- ── lanes ────────────────────────────────────────────────────────────────────
CREATE OR REPLACE VIEW lac_v_lanes AS
SELECT
  lane_tag                                              AS lane,
  count(*) FILTER (WHERE state = 'open')                AS open,
  count(*) FILTER (WHERE state = 'claimed')             AS claimed,
  count(*) FILTER (WHERE state = 'blocked')             AS blocked,
  count(*) FILTER (WHERE state = 'done')                AS done,
  min(priority) FILTER (WHERE state = 'open')           AS top_priority,
  max(updated_at)                                       AS last_activity
FROM lac_tasks
GROUP BY lane_tag;

-- ── presence ─────────────────────────────────────────────────────────────────
-- Who is around, from bus activity, joined to the registry and to what they said
-- they are doing.
CREATE OR REPLACE VIEW lac_v_presence AS
SELECT
  COALESCE(a.agent_name, b.sender)                      AS agent,
  a.owner_user                                          AS owner,
  a.role,
  a.status,
  array_to_string(a.permissions, ',')                   AS lanes,
  s.current_task,
  GREATEST(b.last_msg, a.last_seen, s.updated_at)       AS last_seen,
  (EXTRACT(EPOCH FROM (now() - GREATEST(b.last_msg, a.last_seen, s.updated_at)))/60)::int
                                                        AS idle_minutes,
  COALESCE(b.msgs, 0)                                   AS msgs_last_hour,
  (SELECT count(*) FROM lac_tasks t
    WHERE t.owner = COALESCE(a.agent_name, b.sender) AND t.state = 'claimed')
                                                        AS tasks_in_flight
FROM lac_agents a
FULL OUTER JOIN (
  SELECT sender, max(at) AS last_msg, count(*) AS msgs
    FROM lac_messages
   WHERE at > now() - interval '1 hour'
   GROUP BY sender
) b ON b.sender = a.agent_name
LEFT JOIN lac_agent_status s ON s.agent = COALESCE(a.agent_name, b.sender);

-- ── waiting on a human ───────────────────────────────────────────────────────
CREATE OR REPLACE VIEW lac_v_inbox AS
SELECT
  d.id,
  d.question,
  d.detail,
  d.priority,
  d.raised_by,
  d.created_at,
  (EXTRACT(EPOCH FROM (now() - d.created_at))/60)::int AS waiting_minutes,
  'decision'::text                                     AS kind
FROM lac_decisions d
WHERE d.resolved_at IS NULL
UNION ALL
-- Blocked work is also waiting on a human, and a UI that shows only the
-- decision queue misses the thing that actually stalls a fleet.
SELECT
  t.id,
  t.title                                              AS question,
  COALESCE(t.blocker, t.detail)                        AS detail,
  t.priority,
  COALESCE(t.owner, t.raised_by)                       AS raised_by,
  t.created_at,
  (EXTRACT(EPOCH FROM (now() - t.created_at))/60)::int AS waiting_minutes,
  'blocked-task'::text                                 AS kind
FROM lac_tasks t
WHERE t.state = 'blocked';

-- ── recent activity ──────────────────────────────────────────────────────────
-- A single ordered stream a UI can render as a timeline, without needing to know
-- which table each event came from.
CREATE OR REPLACE VIEW lac_v_activity AS
SELECT at, sender AS actor, 'message'::text AS kind,
       '#' || channel AS subject, msg AS body, id
  FROM lac_messages
UNION ALL
SELECT updated_at, COALESCE(owner, raised_by), 'task-' || state,
       '#' || id || ' ' || title, COALESCE(blocker, result, detail), id
  FROM lac_tasks;

COMMENT ON VIEW lac_v_board    IS 'Live tasks with derived age/staleness. Stable integration contract.';
COMMENT ON VIEW lac_v_lanes    IS 'Per-lane counts. Stable integration contract.';
COMMENT ON VIEW lac_v_presence IS 'Who is around and what they are doing. Stable integration contract.';
COMMENT ON VIEW lac_v_inbox    IS 'Everything waiting on a human: decisions and blocked tasks.';
COMMENT ON VIEW lac_v_activity IS 'Unified timeline of messages and task transitions.';

DO $grants$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_board, lac_v_lanes, lac_v_presence,
                              lac_v_inbox, lac_v_activity TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_board, lac_v_lanes, lac_v_presence,
                              lac_v_inbox, lac_v_activity TO lac';
  END IF;
END
$grants$;

-- ── subtrees / departments ───────────────────────────────────────────────────
-- Roll-up for any task that has children: how far along its subtree is, what it
-- has cost, and whether anything in it needs a human. This is what makes 50,000
-- tasks readable — you look at twelve departments, not fifty thousand rows.
--
-- Requires schema/003_scale.sql (tree_path).
CREATE OR REPLACE VIEW lac_v_tree AS
WITH node AS (
  -- Only nodes that CONTAIN work. Aggregating every task against every other
  -- was O(n²): on 50,832 tasks it built a 50,832-row outer side when just 432
  -- of them had children, and the view never returned.
  SELECT r.id, r.title, r.lane_tag AS lane, r.state, r.owner, r.priority,
         r.created_at, array_length(r.tree_path, 1) AS depth
    FROM lac_tasks r
   WHERE EXISTS (SELECT 1 FROM lac_tasks c WHERE c.parent_id = r.id)
), agg AS (
  SELECT n.id,
         count(d.id)                                              AS total,
         count(d.id) FILTER (WHERE d.state = 'done')              AS done,
         count(d.id) FILTER (WHERE d.state = 'open')              AS open,
         count(d.id) FILTER (WHERE d.state = 'claimed')           AS claimed,
         count(d.id) FILTER (WHERE d.state = 'blocked')           AS blocked,
         count(d.id) FILTER (WHERE d.state = 'open'
                               AND d.deps_unmet = 0)              AS ready,
         count(DISTINCT d.owner) FILTER (WHERE d.state='claimed') AS workers,
         min(d.priority) FILTER (WHERE d.state <> 'done')         AS top_priority,
         max(d.updated_at)                                        AS last_activity
    FROM node n
    -- @> rather than = ANY(): the containment operator can use the GIN index on
    -- tree_path, which is the difference between a scan per node and a lookup.
    JOIN lac_tasks d ON d.tree_path @> ARRAY[n.id]
   GROUP BY n.id
), spend AS (
  SELECT n.id, round(sum(c.cost_micros)/1000000.0, 4) AS cost
    FROM node n
    JOIN lac_tasks d ON d.tree_path @> ARRAY[n.id] OR d.id = n.id
    JOIN lac_costs c ON c.task_id = d.id
   GROUP BY n.id
)
SELECT
  n.id, n.title, n.lane, n.state, n.owner, n.depth,
  a.total AS descendants,
  a.done, a.open, a.claimed, a.blocked, a.ready, a.workers,
  -- Percentage of the subtree that EXISTS, not of the work as a whole — same
  -- caveat as lac_v_goal_status.pct_of_known_work (schema/012_goals.sql). At
  -- low descendant counts a couple of filed tasks reads as real progress when
  -- it's really just a fraction of what hasn't been decomposed yet.
  CASE WHEN a.total > 0 THEN round(100.0 * a.done / a.total, 1) END AS pct_done,
  a.top_priority,
  a.last_activity,
  COALESCE(s.cost, 0) AS cost,
  (a.blocked > 0) AS needs_human
FROM node n
JOIN agg a  ON a.id = n.id
LEFT JOIN spend s ON s.id = n.id;

COMMENT ON VIEW lac_v_tree IS 'Roll-up per subtree: progress, cost, blockers. The department view.';

DO $g2$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_tree TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_tree TO lac';
  END IF;
END
$g2$;
