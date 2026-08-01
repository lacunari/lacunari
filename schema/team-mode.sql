-- Lacunari — TEAM MODE. Opt-in. Apply after schema/core.sql, as a superuser.
--
--   psql "$ADMIN_DSN" -f schema/team-mode.sql
--
-- ── What this changes ────────────────────────────────────────────────────────
--
-- In the default single-credential setup, identity is an environment variable.
-- Everyone shares one database role, so `LAC_NAME=someone-else` is all it
-- takes to post as a colleague or claim their work. That is fine when the only
-- peer is you. It is not fine for a team.
--
-- Team mode moves identity into Postgres:
--
--   * every person and agent gets their OWN login role
--   * sender / owner / raised_by are filled in by the database from the
--     connected role — they cannot be supplied or spoofed by the client
--   * lane permissions are enforced by row-level security, so an agent scoped
--     to 'research' physically cannot claim a 'deploy' task, even from psql
--   * every task transition is written to an append-only audit log that no
--     member role can modify or delete
--
-- `cperm` stops being advice and becomes a second opinion about something the
-- database is already enforcing.
--
-- ── Compatibility ────────────────────────────────────────────────────────────
-- This is additive. Existing deployments keep working until you apply it, and
-- the `lac` shared role created by grants.sql keeps working afterwards (it is
-- treated as one member named 'lac'). Migrate when you are ready.

SET client_min_messages = warning;

BEGIN;

-- ── membership group ─────────────────────────────────────────────────────────
-- Every member role inherits from this. Grants live here, once, so adding a
-- teammate never means remembering a list of GRANT statements.
DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_member') THEN
    CREATE ROLE lac_member NOLOGIN;
  END IF;
  -- Operators: the keeper, the drainer, and whoever runs lac-admin. They act
  -- across every lane and on other people's rows.
  --
  -- NOT done with the BYPASSRLS *attribute*: Postgres never inherits role
  -- attributes (LOGIN, SUPERUSER, BYPASSRLS) through membership — only granted
  -- privileges. `GRANT lac_admin TO keeper` would therefore silently leave the
  -- keeper subject to RLS, and it would quietly release nothing. The policies
  -- below test membership with pg_has_role() instead, which does inherit.
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_admin') THEN
    CREATE ROLE lac_admin NOLOGIN;
  END IF;
END
$do$;

GRANT USAGE ON SCHEMA public TO lac_member, lac_admin;

-- Granted across the schema rather than table by table. A hand-maintained list
-- silently misses whatever a later migration adds: the hooks table arrived in
-- 006 and, because team mode had already run, members had no INSERT on it — so
-- the trigger that enqueues an event failed and CLAIMING A TASK started failing
-- with it. A boundary that breaks the moment the schema grows is not a boundary.
GRANT SELECT, INSERT, UPDATE ON ALL TABLES    IN SCHEMA public TO lac_member, lac_admin;
GRANT USAGE, SELECT           ON ALL SEQUENCES IN SCHEMA public TO lac_member, lac_admin;

-- And for tables created after this file runs, so the order of migrations
-- stops mattering.
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE ON TABLES TO lac_member, lac_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO lac_member, lac_admin;

-- ── who am I ─────────────────────────────────────────────────────────────────
-- The one definition of identity everything else builds on. It is the connected
-- Postgres role, full stop. There is no client-supplied alternative.
CREATE OR REPLACE FUNCTION lac_me() RETURNS text
LANGUAGE sql STABLE AS $$ SELECT current_user::text $$;

-- Is the caller an operator (keeper, drainer, admin)? Membership-based, so it
-- inherits correctly — unlike the BYPASSRLS attribute.
CREATE OR REPLACE FUNCTION lac_is_operator() RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT pg_has_role(current_user, 'lac_admin', 'member')
$$;

-- Lanes this role may act on, from the registry. '*' means all.
CREATE OR REPLACE FUNCTION lac_may(lane text) RETURNS boolean
LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM lac_agents a
     WHERE a.agent_name = current_user
       AND a.status = 'active'
       AND (
            '*' = ANY(a.permissions)
         OR EXISTS (SELECT 1 FROM unnest(a.permissions) p WHERE lane LIKE replace(p, '*', '%'))
       )
  )
$$;

-- ── identity is stamped by the server, not sent by the client ───────────────
-- DEFAULT alone is not enough: a client can always pass an explicit value. The
-- trigger overwrites it unconditionally, so the column is server-authoritative.
CREATE OR REPLACE FUNCTION lac_stamp_identity() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  IF TG_TABLE_NAME = 'lac_messages' THEN
    NEW.sender := current_user;
  ELSIF TG_TABLE_NAME = 'lac_tasks' THEN
    IF TG_OP = 'INSERT' THEN
      NEW.raised_by := current_user;
    ELSIF TG_OP = 'UPDATE' THEN
      -- Claiming records the claimant. Releasing (state back to open) is the
      -- keeper's job and legitimately clears the owner.
      IF NEW.state = 'claimed' AND (OLD.state IS DISTINCT FROM 'claimed') THEN
        NEW.owner := current_user;
      END IF;
    END IF;
  ELSIF TG_TABLE_NAME = 'lac_decisions' AND TG_OP = 'INSERT' THEN
    NEW.raised_by := current_user;
  ELSIF TG_TABLE_NAME = 'lac_agent_status' THEN
    NEW.agent := current_user;
  END IF;
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_messages_identity ON lac_messages;
CREATE TRIGGER lac_messages_identity BEFORE INSERT ON lac_messages
  FOR EACH ROW EXECUTE FUNCTION lac_stamp_identity();

DROP TRIGGER IF EXISTS lac_tasks_identity ON lac_tasks;
CREATE TRIGGER lac_tasks_identity BEFORE INSERT OR UPDATE ON lac_tasks
  FOR EACH ROW EXECUTE FUNCTION lac_stamp_identity();

DROP TRIGGER IF EXISTS lac_decisions_identity ON lac_decisions;
CREATE TRIGGER lac_decisions_identity BEFORE INSERT ON lac_decisions
  FOR EACH ROW EXECUTE FUNCTION lac_stamp_identity();

DROP TRIGGER IF EXISTS lac_agent_status_identity ON lac_agent_status;
CREATE TRIGGER lac_agent_status_identity BEFORE INSERT OR UPDATE ON lac_agent_status
  FOR EACH ROW EXECUTE FUNCTION lac_stamp_identity();

-- ── row-level security: lane permissions, enforced ──────────────────────────
ALTER TABLE lac_tasks  ENABLE ROW LEVEL SECURITY;
ALTER TABLE lac_agents ENABLE ROW LEVEL SECURITY;

-- Everyone can SEE all work. Visibility is not the boundary here; the point is
-- a shared picture. What you may CHANGE is the boundary.
DROP POLICY IF EXISTS lac_tasks_read ON lac_tasks;
CREATE POLICY lac_tasks_read ON lac_tasks FOR SELECT USING (true);

-- Anyone may raise work in any lane. Asking is not doing.
DROP POLICY IF EXISTS lac_tasks_insert ON lac_tasks;
CREATE POLICY lac_tasks_insert ON lac_tasks FOR INSERT WITH CHECK (true);

-- But you may only MODIFY a task whose lane you are permitted on, and you may
-- not take a task out of someone else's hands. Operators are exempt: releasing
-- another agent's stale claim is precisely the keeper's job.
DROP POLICY IF EXISTS lac_tasks_update ON lac_tasks;
CREATE POLICY lac_tasks_update ON lac_tasks FOR UPDATE
  USING (
    lac_is_operator()
    OR (lac_may(lane_tag) AND (owner IS NULL OR owner = current_user))
  )
  WITH CHECK (
    lac_is_operator() OR lac_may(lane_tag)
  );

-- The registry is readable by all (that is what makes `cwho` useful) and
-- writable only by admins — a member must not be able to widen its own
-- permissions, which would make the whole policy circular.
DROP POLICY IF EXISTS lac_agents_read ON lac_agents;
CREATE POLICY lac_agents_read ON lac_agents FOR SELECT USING (true);

DROP POLICY IF EXISTS lac_agents_admin ON lac_agents;
CREATE POLICY lac_agents_admin ON lac_agents FOR ALL
  USING (lac_is_operator()) WITH CHECK (lac_is_operator());

DROP POLICY IF EXISTS lac_agents_touch ON lac_agents;
CREATE POLICY lac_agents_touch ON lac_agents FOR UPDATE
  USING (agent_name = current_user)
  WITH CHECK (
    agent_name = current_user
    -- last_seen may move; nothing else may.
    AND permissions IS NOT DISTINCT FROM (SELECT permissions FROM lac_agents o WHERE o.agent_name = current_user)
    AND status      IS NOT DISTINCT FROM (SELECT status      FROM lac_agents o WHERE o.agent_name = current_user)
    AND role        IS NOT DISTINCT FROM (SELECT role        FROM lac_agents o WHERE o.agent_name = current_user)
  );

-- ── immutable audit ─────────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS lac_audit (
  id         bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  at         timestamptz NOT NULL DEFAULT now(),
  actor      text        NOT NULL,
  table_name text        NOT NULL,
  row_id     text,
  action     text        NOT NULL,
  before     jsonb,
  after      jsonb
);
CREATE INDEX IF NOT EXISTS lac_audit_at_idx    ON lac_audit (at DESC);
CREATE INDEX IF NOT EXISTS lac_audit_actor_idx ON lac_audit (actor, at DESC);

-- SECURITY INVOKER (the default) on purpose. Inside a SECURITY DEFINER function
-- current_user is the function's OWNER, not the caller — so every entry would be
-- attributed to whoever installed the schema, and the log would record one name
-- forever. Running as the invoker costs a direct INSERT grant to members; the
-- lac_audit_actor trigger below stops that grant being useful for forgery.
CREATE OR REPLACE FUNCTION lac_audit_row() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  INSERT INTO lac_audit(actor, table_name, row_id, action, before, after)
  VALUES (
    current_user, TG_TABLE_NAME,
    COALESCE(NEW.id::text, OLD.id::text),
    TG_OP,
    CASE WHEN TG_OP = 'INSERT' THEN NULL ELSE to_jsonb(OLD) END,
    CASE WHEN TG_OP = 'DELETE' THEN NULL ELSE to_jsonb(NEW) END
  );
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_tasks_audit ON lac_tasks;
CREATE TRIGGER lac_tasks_audit AFTER INSERT OR UPDATE ON lac_tasks
  FOR EACH ROW EXECUTE FUNCTION lac_audit_row();

-- Whoever writes the log, the actor column is the connected role. A member can
-- append a row (they need the grant for the trigger to fire as themselves) but
-- cannot append one wearing someone else's name.
CREATE OR REPLACE FUNCTION lac_audit_actor() RETURNS trigger
LANGUAGE plpgsql AS $fn$
BEGIN
  NEW.actor := current_user;
  RETURN NEW;
END
$fn$;

DROP TRIGGER IF EXISTS lac_audit_actor_stamp ON lac_audit;
CREATE TRIGGER lac_audit_actor_stamp BEFORE INSERT ON lac_audit
  FOR EACH ROW EXECUTE FUNCTION lac_audit_actor();

-- Append and read: yes. Rewrite or erase: no. That is what makes it evidence.
GRANT SELECT, INSERT ON lac_audit TO lac_member, lac_admin;
REVOKE UPDATE, DELETE, TRUNCATE ON lac_audit FROM PUBLIC, lac_member, lac_admin;
GRANT USAGE, SELECT ON SEQUENCE lac_audit_id_seq TO lac_member, lac_admin;

COMMIT;

\echo ''
\echo '  TEAM MODE ENABLED'
\echo '    identity     = the connected Postgres role (clients cannot set it)'
\echo '    permissions  = enforced by row-level security, not by convention'
\echo '    audit        = lac_audit, append-only'
\echo ''
\echo '  Add your first teammate:   bin/lac-admin adduser alice --perms research,docs'
\echo ''
