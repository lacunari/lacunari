-- Lacunari — standalone path claims. Apply after 021_goal_kind.sql.
--
-- ── The hole this closes ─────────────────────────────────────────────────────
-- 016_locks.sql lets a TASK declare the paths it will touch, and claiming the
-- task locks them. That covers the common case, but not two real ones:
--
--   - Ongoing exclusive work that is not naturally one task — a long edit
--     session on a single hot file, held for as long as it takes, not for the
--     lifetime of whichever task happened to be open when the edit started.
--   - A shared artefact two DIFFERENT tasks would both regenerate — a build
--     output, a savefile, a generated table — where the thing that needs
--     protecting is the path itself, not any one task's claim on it.
--
-- Both were reported as real collisions: a double-swap bug and a stale-stub
-- SIGBUS, both from two workers touching one file with no lock between them
-- because neither had a task to hang a path declaration off.
--
-- ── Reuses the existing lease, does not reinvent it ──────────────────────────
-- A task's claim already has a heartbeat and a keeper that reaps it on death.
-- A standalone hold gets the identical lease and the identical keeper pattern
-- (tasks/lac-keeper.sh, same UPDATE-by-timestamp shape) rather than a new kind
-- of expiry, because a second lease policy is a second thing to get wrong.
--
-- ── One holder per path, not read/write coexistence ──────────────────────────
-- lac_task_paths lets many readers share a path and only excludes writers.
-- A standalone hold does not: it is exclusive regardless of `mode`. The real
-- complaints this closes were both about exclusive ownership of one file, and
-- partially reimplementing reader coexistence for a table with no task to
-- scope "who is reading together" to would be a second, subtly different
-- locking model wearing the first one's clothes. `mode` is kept only as
-- reporting metadata — what the holder says they are doing with it.
--
-- ── Extends lac_v_path_holders rather than adding a second "who holds what" ──
-- lac_path_conflicts() and lac_change_lock_conflicts() (020_land_locks.sql)
-- both already ask "who holds this path" through that one view. A standalone
-- hold needs to answer to both without either one learning a second table
-- exists — see the view below.

SET client_min_messages = warning;

BEGIN;

CREATE TABLE IF NOT EXISTS lac_path_claims (
  path         text PRIMARY KEY,
  owner        text NOT NULL,
  mode         text NOT NULL DEFAULT 'write',
  lane_tag     text NOT NULL DEFAULT 'general',
  claimed_at   timestamptz NOT NULL DEFAULT now(),
  heartbeat_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT lac_path_claims_mode_check CHECK (mode IN ('read','write'))
);

-- Same shape as lac_v_path_holders' task branch, so a caller that was already
-- reading this view sees standalone holds appear with no code change. task_id
-- is NULL for these rows — that is the signal a caller can use to tell the two
-- apart, not a new column to learn.
CREATE OR REPLACE VIEW lac_v_path_holders AS
SELECT tp.path,
       tp.mode,
       t.id      AS task_id,
       t.title,
       t.owner,
       t.claimed_at,
       t.heartbeat_at
FROM lac_task_paths tp
JOIN lac_tasks t ON t.id = tp.task_id
WHERE t.state = 'claimed'
UNION ALL
SELECT pc.path,
       pc.mode,
       NULL::integer AS task_id,
       '(standalone hold, lane ' || pc.lane_tag || ')' AS title,
       pc.owner,
       pc.claimed_at,
       pc.heartbeat_at
FROM lac_path_claims pc;

COMMENT ON VIEW lac_v_path_holders IS
  'Paths currently locked, by a live task claim OR a standalone hold. Releasing either releases the path.';

-- lac_path_conflicts(tid) (016_locks.sql) compares h.task_id <> tid to exclude
-- a task's own holds from its own conflict list. A standalone hold's task_id
-- is NULL, and NULL <> tid is NULL — never true — which would have silently
-- dropped every standalone hold out of every task's conflict check. Redefined
-- with IS DISTINCT FROM, the NULL-safe form, so standalone holds are seen.
CREATE OR REPLACE FUNCTION lac_path_conflicts(tid integer)
RETURNS TABLE (path text, holder_task integer, holder text, holder_title text)
LANGUAGE sql STABLE AS $$
  SELECT h.path, h.task_id, COALESCE(h.owner,'?'), h.title
    FROM lac_task_paths mine
    JOIN lac_v_path_holders h ON h.path = mine.path
   WHERE mine.task_id = tid
     AND h.task_id IS DISTINCT FROM tid
     AND (mine.mode = 'write' OR h.mode = 'write')
$$;

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_path_claims TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_path_claims TO lac';
  END IF;
END
$g$;

COMMIT;
