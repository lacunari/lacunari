#!/usr/bin/env bash
# tests/idempotence.sh — every migration must be safe to run again.
#
# This exists because the installer aborted half-way through on an existing
# install. 002 tried to CREATE OR REPLACE a function that 005 had widened, and
# 018 tried to drop a column that 020 had appended to a view — Postgres forbids
# both. The install stopped at the first one, so the new CLIs were never
# symlinked and nothing said why.
#
# No suite caught it because every suite builds a FRESH database. "Safe to
# re-run" was documented and never tested. This tests it the only way that
# actually proves anything: apply the whole schema twice and insist that the
# second pass is silent.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

BASE="${LAC_TEST_DSN:?LAC_TEST_DSN not set}"
ADMIN="${BASE%/*}"
DB=lac_test_idem
psql "$BASE" -qc "DROP DATABASE IF EXISTS $DB;" >/dev/null 2>&1
psql "$BASE" -qc "CREATE DATABASE $DB;" >/dev/null 2>&1 || { echo "✗ could not create $DB" >&2; exit 1; }
DSN="$ADMIN/$DB"

# Numeric order, exactly as install.sh applies them, plus the optional files.
FILES="core grants 002_fleet 003_scale 004_reconcile 005_effort 006_integrate
       007_provenance 008_library 009_federation 010_facets 011_web 012_goals
       013_code 014_withdraw 015_lines 016_locks 017_forks 018_changes
       019_merge 020_land_locks views"

suite "FIRST PASS — A FRESH INSTALL"
for f in $FILES; do
  ok "apply $f" psql "$DSN" -v ON_ERROR_STOP=1 -q -f "$REPO/schema/$f.sql"
done

suite "SECOND PASS — THE UPGRADE PATH"
# The one that was broken. ON_ERROR_STOP matters here: without it psql runs every
# statement, reports nothing and exits 0, so an aborted transaction looks clean.
for f in $FILES; do
  ok "re-apply $f" psql "$DSN" -v ON_ERROR_STOP=1 -q -f "$REPO/schema/$f.sql"
done

suite "AND THE SCHEMA STILL WORKS"
q() { psql "$DSN" -tAqc "$1"; }
# Widened functions must have kept their WIDER shape, not been reverted by the
# earlier migration re-running over them.
eq "budget_exceeded kept its widened shape" "5" \
   "$(q "SELECT array_length(proallargtypes,1) - pronargs
           FROM pg_proc WHERE proname='lac_budget_exceeded';")"
eq "and reports human minutes"  "1" \
   "$(q "SELECT (prosrc LIKE '%lac_minutes_today%')::int::text
           FROM pg_proc WHERE proname='lac_budget_exceeded';")"
# The view that 020 widens must still have the column 020 added.
eq "lac_v_changes kept its locked column" "1" \
   "$(q "SELECT count(*) FROM information_schema.columns
          WHERE table_name='lac_v_changes' AND column_name='locked';")"
# And the behaviour 020 installs must still be in force.
eq "land locks are still on" "1" \
   "$(q "SELECT (to_regprocedure('lac_change_lock_conflicts(integer)') IS NOT NULL)::int::text;")"
eq "claimable still consults path locks" "1" \
   "$(q "SELECT (prosrc LIKE '%lac_paths_free%')::int::text
           FROM pg_proc WHERE proname='lac_claimable';")"
# Nothing should have been left in a broken state.
eq "no invalid objects" "0" \
   "$(q "SELECT count(*) FROM pg_class WHERE relkind='v' AND NOT relispopulated AND relnamespace='public'::regnamespace;")"

psql "$BASE" -qc "DROP DATABASE IF EXISTS $DB;" >/dev/null 2>&1
report
