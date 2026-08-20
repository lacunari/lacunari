#!/usr/bin/env bash
# tests/lib.sh — assertions and a throwaway database, shared by every suite.
#
# Sourced, never run directly. Provides:
#   ok / deny / eq / contains / not_contains   assertions
#   report                                     summary + exit status
#   lac_test_db <name>                       a fresh database with the schema
#
# Tests talk to LAC_TEST_DSN (an admin connection). run-all.sh sets it up.
set -u

TESTS_PASS=0
TESTS_FAIL=0
declare -a TESTS_FAILED=()

_green() { printf '\033[32m%s\033[0m' "$1"; }
_red()   { printf '\033[31m%s\033[0m' "$1"; }
_dim()   { printf '\033[2m%s\033[0m'  "$1"; }

_pass() { printf '  %s %s\n' "$(_green ✓)" "$1"; TESTS_PASS=$((TESTS_PASS+1)); }
_fail() {
  printf '  %s %s\n' "$(_red ✗)" "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$(_dim "$2")"
  TESTS_FAIL=$((TESTS_FAIL+1)); TESTS_FAILED+=("$1")
}

# ok <name> <command…>   — command must succeed
ok() {
  local name="$1"; shift
  local out
  if out="$("$@" 2>&1)"; then _pass "$name"
  else _fail "$name" "exit $? — ${out:0:200}"; fi
}

# deny <name> <command…>  — command must FAIL. A security control that has
# stopped working usually still exits 0, so this is the assertion that matters.
deny() {
  local name="$1"; shift
  local out
  if out="$("$@" 2>&1)"; then _fail "$name" "succeeded but should have been refused — ${out:0:200}"
  else _pass "$name"; fi
}

# eq <name> <expected> <actual>
eq() {
  if [ "$2" = "$3" ]; then _pass "$1"
  else _fail "$1" "expected [$2], got [$3]"; fi
}

# contains <name> <needle> <haystack>
contains() {
  case "$3" in
    *"$2"*) _pass "$1" ;;
    *) _fail "$1" "expected to find [$2] in: ${3:0:200}" ;;
  esac
}

not_contains() {
  case "$3" in
    *"$2"*) _fail "$1" "did NOT expect [$2] in: ${3:0:200}" ;;
    *) _pass "$1" ;;
  esac
}

# shell_ok <name> <shell snippet>  — for pipelines and redirections
shell_ok()   { local n="$1"; shift; if eval "$*" >/dev/null 2>&1; then _pass "$n"; else _fail "$n" "snippet failed: $*"; fi; }
shell_deny() { local n="$1"; shift; if eval "$*" >/dev/null 2>&1; then _fail "$n" "snippet succeeded but should not: $*"; else _pass "$n"; fi; }

suite() { printf '\n\033[1m%s\033[0m\n' "$1"; }

report() {
  printf '\n'
  if [ "$TESTS_FAIL" -eq 0 ]; then
    printf '  %s  %d passed\n\n' "$(_green PASS)" "$TESTS_PASS"
    return 0
  fi
  printf '  %s  %d passed, %d failed\n' "$(_red FAIL)" "$TESTS_PASS" "$TESTS_FAIL"
  for f in "${TESTS_FAILED[@]}"; do printf '        - %s\n' "$f"; done
  printf '\n'
  return 1
}

# ── database helpers ─────────────────────────────────────────────────────────
# A fresh database per suite, so suites cannot contaminate each other.
# ON_ERROR_STOP is not optional here. Without it psql runs every statement,
# reports nothing, and EXITS 0 — so a migration whose transaction aborted looked
# like a clean install and the suite ran against a schema that was silently
# missing a whole layer.
_apply() { psql "$1" -v ON_ERROR_STOP=1 -q -f "$2" >/dev/null 2>&1; }

lac_test_db() {
  local name="$1" base="${LAC_TEST_DSN:?LAC_TEST_DSN not set}" admin dsn
  admin="${base%/*}"                       # strip the database from the DSN
  psql "$base" -qc "DROP DATABASE IF EXISTS $name;" >/dev/null 2>&1
  psql "$base" -qc "CREATE DATABASE $name;" >/dev/null 2>&1 || return 1
  dsn="$admin/$name"
  _apply "$dsn" "$REPO/schema/core.sql" || return 1
  _apply "$dsn" "$REPO/schema/002_fleet.sql" || return 1
  _apply "$dsn" "$REPO/schema/003_scale.sql" || return 1
  _apply "$dsn" "$REPO/schema/004_reconcile.sql" || return 1
  _apply "$dsn" "$REPO/schema/005_effort.sql" || return 1
  _apply "$dsn" "$REPO/schema/006_integrate.sql" || return 1
  _apply "$dsn" "$REPO/schema/007_provenance.sql" || return 1
  _apply "$dsn" "$REPO/schema/008_library.sql" || return 1
  _apply "$dsn" "$REPO/schema/009_federation.sql" || return 1
  _apply "$dsn" "$REPO/schema/010_facets.sql" || return 1
  _apply "$dsn" "$REPO/schema/011_web.sql" || return 1
  _apply "$dsn" "$REPO/schema/012_goals.sql" || return 1
  _apply "$dsn" "$REPO/schema/013_code.sql" || return 1
  _apply "$dsn" "$REPO/schema/014_withdraw.sql" || return 1
  _apply "$dsn" "$REPO/schema/015_lines.sql" || return 1
  _apply "$dsn" "$REPO/schema/016_locks.sql" || return 1
  _apply "$dsn" "$REPO/schema/017_forks.sql" || return 1
  _apply "$dsn" "$REPO/schema/018_changes.sql" || return 1
  _apply "$dsn" "$REPO/schema/019_merge.sql" || return 1
  _apply "$dsn" "$REPO/schema/020_land_locks.sql" || return 1
  _apply "$dsn" "$REPO/schema/021_goal_kind.sql" || return 1
  _apply "$dsn" "$REPO/schema/022_path_claims.sql" || return 1
  _apply "$dsn" "$REPO/schema/023_bus_findings.sql" || return 1
  _apply "$dsn" "$REPO/schema/024_validated_attestations.sql" || return 1
  _apply "$dsn" "$REPO/schema/025_finding_contradictions.sql" || return 1
  printf '%s' "$dsn"
}

lac_test_db_team() {
  local dsn; dsn="$(lac_test_db "$1")" || return 1
  _apply "$dsn" "$REPO/schema/team-mode.sql" || return 1
  printf '%s' "$dsn"
}
