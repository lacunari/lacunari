#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Lacunari — installer
#
# Applies the schema to your database and puts the CLIs on your PATH. Idempotent.
#
#   ./install.sh --dry-run       show what it would do, change nothing
#   ./install.sh                 do it
#
# Configure with env vars:
#   LAC_DSN='postgres://lac:pw@host:5432/lac'   the database (see lib/lacdb.sh)
#   BIN_DIR=~/.local/bin                              where CLIs go (default: /usr/local/bin)
#   INSTALL_CRON=1                                    install the keeper cron (default: 0)
#
# No database yet?  `docker compose up -d` starts one with the schema applied.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$REPO/lib/lacdb.sh"

BIN_DIR="${BIN_DIR:-/usr/local/bin}"
INSTALL_CRON="${INSTALL_CRON:-0}"
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --with-cron) INSTALL_CRON=1 ;;
    --no-cron)   INSTALL_CRON=0 ;;
    -h|--help)   sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $arg  (try --help)" >&2; exit 2 ;;
  esac
done

say()  { printf '\n\033[1m▸ %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
skip() { printf '  \033[33m•\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m! %s\033[0m\n' "$*"; }
run()  { if [ "$DRY_RUN" = 1 ]; then printf '  \033[2m(dry-run) %s\033[0m\n' "$*"; else eval "$*"; fi; }

say "Lacunari installer"
printf '  repo      %s\n' "$REPO"
printf '  database  %s\n' "$(lac_conn_describe)"
printf '  bin dir   %s\n' "$BIN_DIR"
[ "$DRY_RUN" = 1 ] && warn "DRY RUN — nothing will be changed"

command -v psql >/dev/null 2>&1 || { echo "✗ psql not found on PATH — install the Postgres client." >&2; exit 1; }
[ -f "$REPO/tasks/ctask" ] || { echo "✗ $REPO does not look like the Lacunari repo." >&2; exit 1; }

if [ "$(_lac_conn_kind)" = "none" ]; then
  echo >&2
  _lac_no_conn || true
  exit 1
fi

# ── 1. schema ────────────────────────────────────────────────────────────────
say "1/3  Schema"
if [ "$DRY_RUN" = 1 ]; then
  run "psql -f schema/core.sql"
else
  if ! PSQL -tAqc 'SELECT 1' >/dev/null 2>&1; then
    echo "✗ cannot reach the database — check your connection settings." >&2; exit 1
  fi
  ok "database reachable"
  PSQL -q -f "$REPO/schema/core.sql" >/dev/null
  ok "core schema applied (idempotent — safe to re-run)"
  PSQL -q -f "$REPO/schema/002_fleet.sql" >/dev/null
  ok "fleet schema applied (dependencies, capabilities, cost)"
  PSQL -q -f "$REPO/schema/003_scale.sql" >/dev/null
  ok "scale schema applied (ready-index, hierarchy, subtree budgets)"
  PSQL -q -f "$REPO/schema/004_reconcile.sql" >/dev/null
  ok "reconciliation applied (policies, observers)"
  PSQL -q -f "$REPO/schema/005_effort.sql" >/dev/null
  ok "effort applied (human time as a budgeted cost)"
  PSQL -q -f "$REPO/schema/006_integrate.sql" >/dev/null
  ok "integration applied (ingest + outbound hooks)"
  PSQL -q -f "$REPO/schema/007_provenance.sql" >/dev/null
  ok "provenance applied (verifiable results)"
  PSQL -q -f "$REPO/schema/008_library.sql" >/dev/null
  ok "library applied (catalogue, search, dedup)"
  PSQL -q -f "$REPO/schema/009_federation.sql" >/dev/null
  ok "federation applied (peer catalogues)"
  PSQL -q -f "$REPO/schema/010_facets.sql" >/dev/null
  ok "facets applied (deep metadata, code symbols, geography)"
  PSQL -q -f "$REPO/schema/011_web.sql" >/dev/null
  ok "web applied (entities, edges, gaps, suggestions)"
  PSQL -q -f "$REPO/schema/012_goals.sql" >/dev/null
  ok "goals applied (objectives, planners, findings)"
  PSQL -q -f "$REPO/schema/013_code.sql" >/dev/null
  ok "code corpus applied (orphans, coverage, code suggestions)"
  PSQL -q -f "$REPO/schema/014_withdraw.sql" >/dev/null
  ok "withdrawal applied (suggestions retract when repaired)"
  PSQL -q -f "$REPO/schema/015_lines.sql" >/dev/null
  ok "product lines applied (variants, drift, backport candidates)"
  PSQL -q -f "$REPO/schema/016_locks.sql" >/dev/null
  ok "path locks applied (a claim protects the files it touches)"
  PSQL -q -f "$REPO/schema/017_forks.sql" >/dev/null
  ok "goal forks applied (competing attempts, inherited findings)"
  PSQL -q -f "$REPO/schema/018_changes.sql" >/dev/null
  ok "changesets applied (N files land together, or none)"
  PSQL -q -f "$REPO/schema/019_merge.sql" >/dev/null
  ok "three-way merge applied (lineage, ancestors, reconciliation)"
  PSQL -q -f "$REPO/schema/020_land_locks.sql" >/dev/null
  ok "land locks applied (a changeset cannot bypass a claim)"
  PSQL -q -f "$REPO/schema/021_goal_kind.sql" >/dev/null
  ok "goal kind applied (a cold-start goal can say what shape of work it is)"
  PSQL -q -f "$REPO/schema/022_path_claims.sql" >/dev/null
  ok "standalone path claims applied (hold a path with no owning task)"
  PSQL -q -f "$REPO/schema/023_bus_findings.sql" >/dev/null
  ok "bus findings applied (structured severity/file on lac say)"
  PSQL -q -f "$REPO/schema/024_validated_attestations.sql" >/dev/null
  ok "validated attestations applied (attest a patch, verify by applying it)"
  PSQL -q -f "$REPO/schema/025_finding_contradictions.sql" >/dev/null
  ok "finding contradictions applied (disagreement is a state, not a message to notice)"
  PSQL -q -f "$REPO/schema/views.sql" >/dev/null
  ok "reporting views applied (cboard + docs/INTEGRATING.md)"
fi

# ── 2. CLIs ──────────────────────────────────────────────────────────────────
# Symlinks, not copies, so `git pull` upgrades every node in place.
say "2/3  CLIs → $BIN_DIR"
CLIS=(
  bin/lac bin/cboard                          # the entry point and the board
  bin/lac-work bin/lac-spend bin/lac-digest bin/lac-replay
  bin/lac-reconcile bin/lac-ingest bin/lac-hook
  bin/lac-attest bin/lac-verify bin/lac-doc bin/lac-peer bin/lac-web bin/lac-goal bin/lac-line bin/lac-change bin/lac-merge
  bus/csend bus/cread bus/cwho bus/cwatch
  tasks/ctask
  identity/cagent identity/cperm bin/lac-admin
  bin/crole rules/crule
  orchestrator/cbuild pods/cpod
  observability/cstatus observability/cask observability/cresolve
)
link_cli() {
  local src="$REPO/$1" name; name="$(basename "$1")"
  [ -f "$src" ] || { warn "missing: $1 (skipped)"; return; }
  if [ "$DRY_RUN" = 1 ]; then run "ln -sfn $src $BIN_DIR/$name"; return; fi
  chmod +x "$src"
  if ln -sfn "$src" "$BIN_DIR/$name" 2>/dev/null; then ok "$name"
  elif sudo ln -sfn "$src" "$BIN_DIR/$name"; then ok "$name (sudo)"
  else warn "could not link $name — check permissions or set BIN_DIR"; fi
}
[ "$DRY_RUN" = 0 ] && [ ! -d "$BIN_DIR" ] && run "mkdir -p '$BIN_DIR'"
for c in "${CLIS[@]}"; do link_cli "$c"; done
[ "$DRY_RUN" = 0 ] && chmod +x "$REPO"/tasks/*.sh "$REPO"/executors/* 2>/dev/null || true

# ── 3. cron ──────────────────────────────────────────────────────────────────
say "3/3  Keeper cron"
if [ "$INSTALL_CRON" != 1 ]; then
  skip "not installed (pass --with-cron)"
  printf '      the keeper releases stale claims and escalates blocked work:\n'
  printf '      */5 * * * * LAC_DSN=... %s/tasks/lac-keeper.sh\n' "$REPO"
else
  LINE="*/5 * * * * LAC_DSN='${LAC_DSN:-}' $REPO/tasks/lac-keeper.sh   # lacunari: keeper"
  if [ "$DRY_RUN" = 1 ]; then run "crontab: + $LINE"; else
    CUR="$(crontab -l 2>/dev/null || true)"
    if printf '%s\n' "$CUR" | grep -Fq 'lacunari: keeper'; then skip "already present"
    else printf '%s\n%s\n' "$CUR" "$LINE" | grep -v '^$' | crontab -; ok "installed"; fi
  fi
fi

say "Done."
cat <<EOF
  1. PATH:      echo \$PATH | tr ':' '\n' | grep -qx '$BIN_DIR' || export PATH="$BIN_DIR:\$PATH"
  2. Identity:  export LAC_NAME=your-name-here
  3. Check it:  lac doctor
  4. Say hi:    lac say "#general" "online"   &&  lac read
  5. The board: lac board          (or: lac status, for one shot)
  6. Work:      lac task add general "first task" "detail" 3  &&  lac mine

  To run queued work unattended, configure an executor and the drainer:
      export LAC_EXECUTOR=$REPO/executors/claude-code
      $REPO/tasks/lac-drain.sh

EOF
[ "$DRY_RUN" = 1 ] && warn "DRY RUN — re-run without --dry-run to apply."
exit 0
