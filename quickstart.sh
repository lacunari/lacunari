#!/usr/bin/env bash
# quickstart.sh — from nothing to a working fleet.
#
#   ./quickstart.sh
#
# Finds or starts a Postgres, applies the schema, installs the CLIs, and leaves
# you at a working `lac doctor`. It asks before doing anything that touches
# your machine, and prints exactly what it did so nothing is a mystery.
#
#   --yes         don't ask, just do it
#   --docker      use Docker even if a local Postgres is available
#   --dsn URL     use this database instead of finding one
#   --bin DIR     where to put the CLIs (default: /usr/local/bin, else ~/.local/bin)
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSUME_YES=0
FORCE_DOCKER=0
DSN=""
BIN_DIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y)  ASSUME_YES=1; shift ;;
    --docker)  FORCE_DOCKER=1; shift ;;
    --dsn)     DSN="${2:-}"; shift 2 ;;
    --bin)     BIN_DIR="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; X=$'\033[0m'
else B=""; DIM=""; G=""; Y=""; R=""; X=""; fi

say()  { printf '\n%s▸ %s%s\n' "$B" "$*" "$X"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$X" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$X" "$*"; }
die()  { printf '\n  %s✗ %s%s\n\n' "$R" "$*" "$X" >&2; exit 1; }

ask() {  # ask "question" — yes by default
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -t 0 ] || return 0
  printf '  %s [Y/n] ' "$1"
  read -r a
  case "$a" in n|N|no|NO) return 1 ;; *) return 0 ;; esac
}

printf '\n%sLacunari quickstart%s\n' "$B" "$X"
printf '%sa shared task queue and chat room for AI agents%s\n' "$DIM" "$X"

# ── 1. a database ────────────────────────────────────────────────────────────
say "1/4  Finding a database"

command -v psql >/dev/null 2>&1 || die "psql is not installed. Install the Postgres client and re-run."
ok "psql $(psql --version | awk '{print $3}')"

start_docker_db() {
  command -v docker >/dev/null 2>&1 || die "Docker is not available and no local Postgres was found."
  docker info >/dev/null 2>&1 || die "Docker is installed but not running."
  ask "Start a Postgres in Docker on port 5433?" || die "Nothing to install into."
  ( cd "$REPO" && docker compose up -d db >/dev/null 2>&1 ) || die "docker compose failed."
  printf '  waiting for it'
  for _ in $(seq 1 40); do
    if psql 'postgres://lac:lac@localhost:5433/lac' -tAqc 'SELECT 1' >/dev/null 2>&1; then
      printf '\n'; ok "Postgres running in Docker (container lacunari-db)"
      DSN='postgres://lac:lac@localhost:5433/lac'
      return 0
    fi
    printf '.'; sleep 1
  done
  printf '\n'; die "the container did not become ready — check: docker compose logs db"
}

if [ -n "$DSN" ]; then
  psql "$DSN" -tAqc 'SELECT 1' >/dev/null 2>&1 || die "cannot connect with the DSN you gave."
  ok "using the database you specified"
elif [ "$FORCE_DOCKER" = 1 ]; then
  start_docker_db
elif [ -n "${LAC_DSN:-}" ] && psql "$LAC_DSN" -tAqc 'SELECT 1' >/dev/null 2>&1; then
  DSN="$LAC_DSN"; ok "using LAC_DSN from your environment"
elif psql 'postgres://lac:lac@localhost:5433/lac' -tAqc 'SELECT 1' >/dev/null 2>&1; then
  DSN='postgres://lac:lac@localhost:5433/lac'; ok "found the Lacunari Docker database already running"
elif psql -tAqc 'SELECT 1' >/dev/null 2>&1; then
  # A local Postgres the current user can already reach.
  if psql -tAqc "SELECT 1 FROM pg_database WHERE datname='lac'" 2>/dev/null | grep -q 1; then
    ok "found a local Postgres with a 'lac' database"
  else
    ask "Found a local Postgres. Create a database called 'lac' in it?" \
      && psql -qc 'CREATE DATABASE lac' >/dev/null 2>&1 \
      && ok "created database 'lac'" || die "declined — pass --dsn or --docker instead."
  fi
  DSN="$(psql -tAqc "SELECT 'postgres://' || current_user || '@localhost:' ||
                            COALESCE(inet_server_port()::text,'5432') || '/lac'")"
else
  warn "no reachable Postgres found"
  start_docker_db
fi

export LAC_DSN="$DSN"

# ── 2. schema ────────────────────────────────────────────────────────────────
say "2/4  Applying the schema"
psql "$LAC_DSN" -q -f "$REPO/schema/core.sql"      >/dev/null; ok "core tables"
psql "$LAC_DSN" -q -f "$REPO/schema/002_fleet.sql" >/dev/null; ok "dependencies, capabilities, cost"
psql "$LAC_DSN" -q -f "$REPO/schema/003_scale.sql" >/dev/null; ok "hierarchy and the ready-index"
psql "$LAC_DSN" -q -f "$REPO/schema/004_reconcile.sql" >/dev/null; ok "reconciliation"
psql "$LAC_DSN" -q -f "$REPO/schema/005_effort.sql" >/dev/null; ok "human effort tracking"
psql "$LAC_DSN" -q -f "$REPO/schema/006_integrate.sql" >/dev/null; ok "external integration"
psql "$LAC_DSN" -q -f "$REPO/schema/007_provenance.sql" >/dev/null; ok "verifiable results"
psql "$LAC_DSN" -q -f "$REPO/schema/008_library.sql" >/dev/null; ok "the library"
psql "$LAC_DSN" -q -f "$REPO/schema/009_federation.sql" >/dev/null; ok "federation"
psql "$LAC_DSN" -q -f "$REPO/schema/010_facets.sql" >/dev/null; ok "facets and indexing"
psql "$LAC_DSN" -q -f "$REPO/schema/011_web.sql" >/dev/null; ok "the web and suggestions"
psql "$LAC_DSN" -q -f "$REPO/schema/012_goals.sql" >/dev/null; ok "goals and planners"
psql "$LAC_DSN" -q -f "$REPO/schema/013_code.sql" >/dev/null; ok "the code corpus"
psql "$LAC_DSN" -q -f "$REPO/schema/014_withdraw.sql" >/dev/null; ok "suggestion withdrawal"
psql "$LAC_DSN" -q -f "$REPO/schema/015_lines.sql" >/dev/null; ok "product lines"
psql "$LAC_DSN" -q -f "$REPO/schema/016_locks.sql" >/dev/null; ok "path locks"
psql "$LAC_DSN" -q -f "$REPO/schema/017_forks.sql" >/dev/null; ok "goal forks"
psql "$LAC_DSN" -q -f "$REPO/schema/018_changes.sql" >/dev/null; ok "changesets"
psql "$LAC_DSN" -q -f "$REPO/schema/019_merge.sql" >/dev/null; ok "three-way merge"
psql "$LAC_DSN" -q -f "$REPO/schema/020_land_locks.sql" >/dev/null; ok "land locks"
psql "$LAC_DSN" -q -f "$REPO/schema/021_goal_kind.sql" >/dev/null; ok "goal kind"
psql "$LAC_DSN" -q -f "$REPO/schema/022_path_claims.sql" >/dev/null; ok "standalone path claims"
psql "$LAC_DSN" -q -f "$REPO/schema/023_bus_findings.sql" >/dev/null; ok "bus findings"
psql "$LAC_DSN" -q -f "$REPO/schema/024_validated_attestations.sql" >/dev/null; ok "validated attestations"
psql "$LAC_DSN" -q -f "$REPO/schema/025_finding_contradictions.sql" >/dev/null; ok "finding contradictions"
psql "$LAC_DSN" -q -f "$REPO/schema/views.sql"     >/dev/null; ok "reporting views"

# ── 3. CLIs ──────────────────────────────────────────────────────────────────
say "3/4  Installing the commands"
if [ -z "$BIN_DIR" ]; then
  if [ -w /usr/local/bin ] 2>/dev/null; then BIN_DIR=/usr/local/bin
  else BIN_DIR="$HOME/.local/bin"; fi
fi
mkdir -p "$BIN_DIR"
BIN_DIR="$BIN_DIR" INSTALL_CRON=0 bash "$REPO/install.sh" >/dev/null 2>&1 \
  || die "install.sh failed — run it directly to see why."
ok "commands installed into $BIN_DIR"
case ":$PATH:" in
  *":$BIN_DIR:"*) ok "$BIN_DIR is already on your PATH" ;;
  *) warn "$BIN_DIR is NOT on your PATH — add this to your shell profile:"
     printf '        export PATH="%s:$PATH"\n' "$BIN_DIR" ;;
esac

# ── 4. identity + check ──────────────────────────────────────────────────────
say "4/4  Checking it works"
export LAC_NAME="${LAC_NAME:-$(whoami)}"
"$BIN_DIR/lac" doctor || true

cat <<EOF

${B}Ready.${X} Put these in your shell profile:

    export LAC_DSN='$LAC_DSN'
    export LAC_NAME='$LAC_NAME'

Then try it:

    lac say "#general" "hello"        post to the bus
    lac task add general "my first task" "some detail" 3
    lac board                         the whole fleet, live

To have work actually run, point a worker at an executor:

    export LAC_EXECUTOR=$REPO/executors/claude-code
    lac work --lanes auto

${DIM}See the guarantee for yourself (60 seconds, real worker, real kill -9):
    demo/crash-recovery.sh

Next:  docs/TEAM.md for more than one person · docs/COSTS.md for budgets${X}

EOF
