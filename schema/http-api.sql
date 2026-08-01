-- Lacunari — roles for the optional HTTP API (PostgREST).
--
-- Deliberately NOT a numbered migration. Numbered files are applied by
-- install.sh on every install; nothing here should be created on a machine that
-- never intends to serve HTTP. Run it only when you want the UI:
--
--   psql "$LAC_DSN" -v pw="$(openssl rand -hex 16)" -f schema/http-api.sql
--
-- ── Why there are two roles ──────────────────────────────────────────────────
-- PostgREST connects as an "authenticator" role that owns no privileges of its
-- own and can only SET ROLE into someone else. An unauthenticated request lands
-- in `lac_anon`; an authenticated one lands in the role named by the JWT, which
-- for a team-mode install is the member's real Postgres role — so the API tells
-- the same truth the CLI does, enforced by the same policies, and there is no
-- second permission system to drift out of sync.
--
-- ⚠️  `lac_anon` gets READ on the reporting views, which means anyone who can
-- reach the HTTP port can read your board, your costs and your library
-- metadata. That is fine on a laptop or behind a VPN and wrong on the open
-- internet. For anything shared, set `db-anon-role` to a role with no grants
-- and require a JWT — see ui/README.md.

\set ON_ERROR_STOP on
SET client_min_messages = warning;

BEGIN;

-- The authenticator: LOGIN, but NOINHERIT so it cannot use the grants of the
-- roles it is a member of. It can only become them explicitly. Without
-- NOINHERIT the whole model collapses into "PostgREST can do anything".
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_authenticator') THEN
    EXECUTE format('CREATE ROLE lac_authenticator LOGIN NOINHERIT PASSWORD %L', :'pw');
  ELSE
    EXECUTE format('ALTER ROLE lac_authenticator LOGIN NOINHERIT PASSWORD %L', :'pw');
  END IF;
END
$$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'lac_anon') THEN
    CREATE ROLE lac_anon NOLOGIN;
  END IF;
END
$$;

GRANT lac_anon TO lac_authenticator;
GRANT USAGE ON SCHEMA public TO lac_anon;

-- Read on the VIEWS only, never the tables. The views are already the project's
-- stable contract (docs/INTEGRATING.md), so the HTTP API inherits that promise
-- for free: rename a column in a table and the API does not move.
--
-- Granting by pattern rather than by list means a view added next month is
-- covered by re-running this file, instead of being silently missing from the
-- API until somebody notices.
DO $$
DECLARE v record;
BEGIN
  FOR v IN SELECT viewname FROM pg_views
            WHERE schemaname = 'public' AND viewname LIKE 'lac\_v\_%'
  LOOP
    EXECUTE format('GRANT SELECT ON public.%I TO lac_anon', v.viewname);
  END LOOP;
END
$$;

COMMIT;

\echo ''
\echo '✓ lac_authenticator and lac_anon ready.'
\echo '  PostgREST connects as lac_authenticator; unauthenticated requests read as lac_anon.'
\echo '  Re-run this file after adding views, so the API picks them up.'
