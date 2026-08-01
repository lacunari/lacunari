-- Lacunari — landing respects the locks. Apply after 019_merge.sql.
--
-- ── The hole ─────────────────────────────────────────────────────────────────
-- 016 made a claim protect the files a task touches, so two workers cannot both
-- rewrite core/auth.py. 018 added changesets, which write to those same paths —
-- and never consulted the locks.
--
-- So the whole guarantee could be walked around: claim nothing, open a
-- changeset, land on a path somebody is actively holding. The lock stopped the
-- honest path and left the other one open, which is the worst kind of security
-- boundary: one that makes people believe they are protected.
--
-- ── The exception that has to exist ──────────────────────────────────────────
-- A changeset attached to a task SHOULD be able to land on the paths that task
-- holds. That is the normal case — the task declared the files, its claim locked
-- them, the work is done, and now it lands. Without that exception the correct
-- workflow would be the one thing forbidden.
--
-- So the rule is: a path may be held by nobody, or by THIS change's own task.
-- Anyone else holding it blocks the land.

SET client_min_messages = warning;

BEGIN;

-- Live claims standing in the way of this changeset, excluding the change's own
-- task. Readers block a land for the same reason a writer blocks a reader: the
-- file is about to move under something that is reading it.
CREATE OR REPLACE FUNCTION lac_change_lock_conflicts(cid integer)
RETURNS TABLE (path text, holder_task integer, holder text, holder_title text)
LANGUAGE sql STABLE AS $$
  SELECT cp.path, h.task_id, COALESCE(h.owner, '?'), h.title
    FROM lac_change_paths cp
    JOIN lac_changes c        ON c.id = cp.change_id
    JOIN lac_v_path_holders h ON h.path = cp.path
   WHERE cp.change_id = cid
     AND h.task_id IS DISTINCT FROM c.task_id
$$;

COMMENT ON FUNCTION lac_change_lock_conflicts(integer) IS
  'Live claims blocking this land, excluding the change''s own task.';

CREATE OR REPLACE FUNCTION lac_change_landable(cid integer) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM lac_changes WHERE id = cid AND state = 'open')
     AND EXISTS (SELECT 1 FROM lac_change_paths WHERE change_id = cid)
     AND NOT EXISTS (SELECT 1 FROM lac_v_change_paths
                      WHERE change_id = cid AND status = 'base_moved')
     AND NOT EXISTS (SELECT 1 FROM lac_changes c
                      JOIN lac_lines l ON l.id = c.line_id
                     WHERE c.id = cid AND l.frozen)
     AND NOT EXISTS (SELECT 1 FROM lac_changes
                     WHERE id = cid AND needs_review AND approved_by IS NULL)
     -- The lock, finally honoured on this path too.
     AND NOT EXISTS (SELECT 1 FROM lac_change_lock_conflicts(cid))
$$;

COMMENT ON FUNCTION lac_change_landable(integer) IS
  'Open, non-empty, nothing moved under it, line not frozen, review satisfied, no foreign lock held.';

-- Landing has to name this reason too, or "cannot land" sends someone reading
-- SQL to find out why.
CREATE OR REPLACE FUNCTION lac_change_land(cid integer, who text DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql AS $fn$
DECLARE n integer; lid integer; blocker record;
BEGIN
  IF NOT lac_change_landable(cid) THEN
    IF EXISTS (SELECT 1 FROM lac_changes WHERE id = cid AND state <> 'open') THEN
      RAISE EXCEPTION 'change #% is not open', cid;
    ELSIF NOT EXISTS (SELECT 1 FROM lac_change_paths WHERE change_id = cid) THEN
      RAISE EXCEPTION 'change #% stages nothing', cid;
    ELSIF EXISTS (SELECT 1 FROM lac_changes c JOIN lac_lines l ON l.id = c.line_id
                   WHERE c.id = cid AND l.frozen) THEN
      RAISE EXCEPTION 'the target line is frozen';
    ELSIF EXISTS (SELECT 1 FROM lac_changes
                   WHERE id = cid AND needs_review AND approved_by IS NULL) THEN
      RAISE EXCEPTION 'change #% needs review and has no approval', cid;
    ELSIF EXISTS (SELECT 1 FROM lac_change_lock_conflicts(cid)) THEN
      SELECT * INTO blocker FROM lac_change_lock_conflicts(cid) LIMIT 1;
      RAISE EXCEPTION '% is held by % on task #% — landing would move it under them',
        blocker.path, blocker.holder, blocker.holder_task;
    ELSE
      RAISE EXCEPTION 'the line moved under change #% — re-stage against it', cid;
    END IF;
  END IF;

  SELECT line_id INTO lid FROM lac_changes WHERE id = cid;

  INSERT INTO lac_line_docs (line_id, path, doc_hash, by_whom)
  SELECT lid, cp.path, cp.doc_hash, who
    FROM lac_change_paths cp WHERE cp.change_id = cid
  ON CONFLICT (line_id, path) DO UPDATE
    SET doc_hash = excluded.doc_hash, at = now(), by_whom = excluded.by_whom;

  GET DIAGNOSTICS n = ROW_COUNT;

  INSERT INTO lac_doc_parents (child_hash, parent_hash, path, relation, by_whom)
  SELECT cp.doc_hash, cp.base_hash, cp.path, 'derived', who
    FROM lac_change_paths cp
   WHERE cp.change_id = cid
     AND cp.base_hash IS NOT NULL
     AND cp.base_hash <> cp.doc_hash
  ON CONFLICT (child_hash, parent_hash) DO NOTHING;

  UPDATE lac_changes SET state = 'landed', landed_at = now() WHERE id = cid;
  RETURN n;
END
$fn$;

-- The board should show a lock block the same way it shows a stale base, or the
-- two failure modes are indistinguishable until you try to land.
DROP VIEW IF EXISTS lac_v_changes;
CREATE VIEW lac_v_changes AS
SELECT c.id,
       c.title,
       l.name                                  AS line,
       c.state,
       c.author,
       c.task_id,
       (SELECT count(*) FROM lac_change_paths cp WHERE cp.change_id = c.id) AS files,
       (SELECT count(*) FROM lac_v_change_paths v
         WHERE v.change_id = c.id AND v.status = 'base_moved')                AS stale,
       c.needs_review,
       c.approved_by,
       lac_change_landable(c.id)             AS landable,
       c.created_at,
       c.landed_at,
       -- Appended, not inserted: CREATE OR REPLACE VIEW can only ADD columns at
       -- the end. Putting this before needs_review aborted the entire migration
       -- and 020 silently did not apply at all.
       (SELECT count(*) FROM lac_change_lock_conflicts(c.id))              AS locked
FROM lac_changes c
JOIN lac_lines l ON l.id = c.line_id;

COMMENT ON VIEW lac_v_changes IS
  'Units of change: files, stale bases, foreign locks, whether they can land.';

COMMIT;
