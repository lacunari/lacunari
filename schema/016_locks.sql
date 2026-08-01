-- Lacunari — path locks. Apply after 015_lines.sql.
--
-- ── The hole this closes ─────────────────────────────────────────────────────
-- Claiming is atomic, so two workers cannot take the same TASK. Nothing stopped
-- two workers taking two DIFFERENT tasks that both rewrite core/auth.py. The
-- collision simply moved from the queue to the file, where it is discovered
-- later and more expensively — which is precisely the failure git's merge
-- conflict represents, arriving after both parties already did the work.
--
-- A task can now declare the paths it will touch. Claiming acquires them. A
-- second task wanting an overlapping path is not claimable until the first
-- finishes, and the worker is told which task holds it and who owns that.
--
-- ── Pessimistic on purpose ───────────────────────────────────────────────────
-- Git is optimistic: edit freely, reconcile afterwards. That is right for humans
-- working async across timezones, and three-way merge is the price.
--
-- At agent speed the arithmetic inverts. Eleven workers can reach for the same
-- file inside the same minute, and an optimistic system tells you about it only
-- after eleven of them spent tokens. Refusing the claim costs one query.
--
-- ── Declared, not inferred ───────────────────────────────────────────────────
-- The lock is on what a task SAYS it will touch. Nothing here can know what a
-- program will actually open, and pretending otherwise would produce a lock
-- that is wrong in both directions. An undeclared task locks nothing and is
-- claimable as before, so this is opt-in per task and does not change the
-- behaviour of any queue that does not use it.

SET client_min_messages = warning;

BEGIN;

CREATE TABLE IF NOT EXISTS lac_task_paths (
  task_id  integer NOT NULL REFERENCES lac_tasks(id) ON DELETE CASCADE,
  path     text    NOT NULL,
  -- A task that only READS a path should not block one that also reads it.
  -- Readers coexist; writers are exclusive. Same rule as any lock manager, and
  -- without it a review task blocks every build task in the same directory.
  mode     text    NOT NULL DEFAULT 'write',
  PRIMARY KEY (task_id, path),
  CONSTRAINT lac_task_paths_mode_check CHECK (mode IN ('read','write'))
);
CREATE INDEX IF NOT EXISTS lac_task_paths_path_idx ON lac_task_paths (path);

-- ── who is holding what, right now ───────────────────────────────────────────
-- Only a live claim holds anything. A done task holds nothing, and a task whose
-- worker died holds nothing the moment the keeper releases it — the lock
-- inherits the lease, so there is no second thing that can leak.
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
WHERE t.state = 'claimed';

COMMENT ON VIEW lac_v_path_holders IS
  'Paths currently locked by a live claim. Releasing or reaping the task releases the path.';

-- Which live claims would collide with this task. Write/write and write/read
-- collide; read/read does not.
CREATE OR REPLACE FUNCTION lac_path_conflicts(tid integer)
RETURNS TABLE (path text, holder_task integer, holder text, holder_title text)
LANGUAGE sql STABLE AS $$
  SELECT h.path, h.task_id, COALESCE(h.owner,'?'), h.title
    FROM lac_task_paths mine
    JOIN lac_v_path_holders h ON h.path = mine.path
   WHERE mine.task_id = tid
     AND h.task_id <> tid
     AND (mine.mode = 'write' OR h.mode = 'write')
$$;

COMMENT ON FUNCTION lac_path_conflicts(integer) IS
  'Live claims blocking this task, with who holds them. Readers do not block readers.';

CREATE OR REPLACE FUNCTION lac_paths_free(tid integer) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT NOT EXISTS (SELECT 1 FROM lac_path_conflicts(tid))
$$;

-- ── the gate everything already goes through ─────────────────────────────────
-- Extending lac_claimable() rather than the CLI is deliberate: ctask, the
-- worker and the drainer all call it, so they cannot drift apart on what
-- "claimable" means. Adding the check in one caller would have created exactly
-- the inconsistency this function exists to prevent.
CREATE OR REPLACE FUNCTION lac_claimable(task_id integer, agent text) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM lac_tasks t
     WHERE t.id = task_id
       AND t.state = 'open'
       AND t.deps_unmet = 0
       AND (t.requires = '{}' OR lac_caps_met(t.id, agent))
       AND lac_paths_free(t.id)
  )
$$;

-- ── what a worker can actually take ──────────────────────────────────────────
-- The board should distinguish "nobody has picked this up" from "this cannot be
-- picked up yet", or people keep trying to claim work that is structurally
-- blocked and conclude the queue is broken.
CREATE OR REPLACE VIEW lac_v_blocked_by_path AS
SELECT t.id            AS task_id,
       t.title,
       t.priority,
       c.path,
       c.holder_task   AS blocked_by_task,
       c.holder        AS held_by,
       c.holder_title  AS their_task
FROM lac_tasks t
CROSS JOIN LATERAL lac_path_conflicts(t.id) c
WHERE t.state = 'open';

COMMENT ON VIEW lac_v_blocked_by_path IS
  'Open tasks that cannot be claimed yet because someone holds a path they need.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_task_paths TO lac_member';
    EXECUTE 'GRANT SELECT ON lac_v_path_holders, lac_v_blocked_by_path TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT, INSERT, UPDATE, DELETE ON lac_task_paths TO lac';
    EXECUTE 'GRANT SELECT ON lac_v_path_holders, lac_v_blocked_by_path TO lac';
  END IF;
END
$g$;

COMMIT;
