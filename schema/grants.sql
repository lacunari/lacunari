-- Lacunari — least-privilege role for Lacunari peers.
--
-- Run this ONCE as a superuser, after schema/core.sql. It creates a `lac`
-- login role that can read and write the five core tables and nothing else —
-- no CREATE, no DROP, no access to the rest of the database.
--
--   psql -U postgres -d lac -v pw="$(openssl rand -hex 16)" -f schema/grants.sql
--
-- Peers then connect as that role:
--   export LAC_DSN='postgres://lac:<pw>@host:5432/lac'
--
-- This matters because every peer on the bus holds these credentials. A fleet
-- where each agent connects as `postgres` is one buggy agent away from losing
-- the database — the permission model in `cperm` is advisory, this one is not.

\if :{?pw}
\else
  \echo '✗ pass a password:  -v pw=...'
  \quit 1
\endif

DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac') THEN
    EXECUTE format('CREATE ROLE lac LOGIN PASSWORD %L', :'pw');
  ELSE
    EXECUTE format('ALTER ROLE lac LOGIN PASSWORD %L', :'pw');
  END IF;
END
$do$;

GRANT CONNECT ON DATABASE :"DBNAME" TO lac;
GRANT USAGE  ON SCHEMA public TO lac;

GRANT SELECT, INSERT, UPDATE ON
  lac_messages, lac_tasks, lac_agents, lac_agent_status, lac_decisions,
  lac_pods, lac_pod_members
  TO lac;

-- Identity columns need the sequences.
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO lac;

-- Deliberately NOT granted: DELETE, TRUNCATE, CREATE, DROP.
-- Tasks and messages are append-and-update only. If you need to purge history,
-- do it as an administrator, on purpose, not as an agent with a loose glob.

\echo '✓ role "lac" ready — connect with postgres://lac:<pw>@host:5432/<db>'
