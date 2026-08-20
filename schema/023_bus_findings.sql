-- Lacunari — structured bus findings. Apply after 022_path_claims.sql.
--
-- ── Why this exists ──────────────────────────────────────────────────────────
-- `lac_messages` is one column of prose (`msg`) and a channel. That is right
-- for chat, and wrong for a fleet reporting concrete findings: with nowhere
-- structured to put "this file, this severity, this is what I found", the only
-- option was writing it all into `msg` — 2-4KB posts nobody can query, only
-- read in order and hope to remember.
--
-- This does not replace `msg` or add a second message type. A finding is still
-- an ordinary bus post — same table, same channel, same `cread` — it just
-- optionally carries three fields a dashboard or a filter can act on instead
-- of grepping prose.

SET client_min_messages = warning;

BEGIN;

ALTER TABLE lac_messages ADD COLUMN IF NOT EXISTS is_finding boolean NOT NULL DEFAULT false;
ALTER TABLE lac_messages ADD COLUMN IF NOT EXISTS file text;
ALTER TABLE lac_messages ADD COLUMN IF NOT EXISTS severity text;

DO $c$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'lac_messages_severity_check') THEN
    ALTER TABLE lac_messages ADD CONSTRAINT lac_messages_severity_check
      CHECK (severity IS NULL OR severity IN ('info','warn','critical'));
  END IF;
END
$c$;

CREATE INDEX IF NOT EXISTS lac_messages_finding_idx ON lac_messages (is_finding, severity) WHERE is_finding;

-- The queryable surface the report asked for: findings only, worst first,
-- across every channel, so "what's critical right now" is one query instead
-- of a scrollback search.
CREATE OR REPLACE VIEW lac_v_bus_findings AS
SELECT id, at, sender, channel, severity, file, msg
  FROM lac_messages
 WHERE is_finding
 ORDER BY CASE severity WHEN 'critical' THEN 0 WHEN 'warn' THEN 1 ELSE 2 END, at DESC;

COMMENT ON VIEW lac_v_bus_findings IS
  'Structured findings posted to the bus, worst severity first. Ordinary chat never appears here.';

DO $g$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    EXECUTE 'GRANT SELECT ON lac_v_bus_findings TO lac_member';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE 'GRANT SELECT ON lac_v_bus_findings TO lac';
  END IF;
END
$g$;

COMMIT;
