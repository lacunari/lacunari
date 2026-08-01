#!/usr/bin/env bash
# demo/crash-recovery.sh — the 60-second demo.
#
#   LAC_DSN=postgres://... demo/crash-recovery.sh
#
# Proves the one thing that separates a durable queue from a to-do list: kill a
# worker mid-task and the work is not lost. It runs against a real database and
# a real worker — nothing here is simulated.
#
# Safe to run against a scratch database. It creates tasks prefixed 'demo-' and
# removes them at the end.
set -u
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do L="$(readlink "$SELF")"; case "$L" in /*) SELF="$L";; *) SELF="$(dirname "$SELF")/$L";; esac; done
REPO="$(cd "$(dirname "$SELF")/.." && pwd)"
# shellcheck source=lib/lacdb.sh
. "${LAC_LIB:-$REPO/lib/lacdb.sh}"
export PATH="$REPO/bin:$REPO/tasks:$REPO/bus:$REPO/identity:$PATH"

export LAC_NAME="${LAC_NAME:-demo}"
export LAC_EXECUTOR="$REPO/executors/shell"
export LAC_STATE_DIR; LAC_STATE_DIR="$(mktemp -d)"
trap 'rm -rf "$LAC_STATE_DIR"; sq1 "DELETE FROM lac_tasks WHERE title LIKE '"'"'demo-%'"'"';" >/dev/null 2>&1' EXIT

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; G=$'\033[32m'; R=$'\033[31m'; Y=$'\033[33m'; X=$'\033[0m'
else B=""; DIM=""; G=""; R=""; Y=""; X=""; fi

say()  { printf '\n%s▸ %s%s\n' "$B" "$*" "$X"; }
note() { printf '  %s%s%s\n' "$DIM" "$*" "$X"; }
run()  { printf '  %s$ %s%s\n' "$DIM" "$*" "$X"; }
pause() { sleep "${LAC_DEMO_PAUSE:-1.2}"; }

state() { sq1 "SELECT state || ' · owner ' || COALESCE(owner,'(none)') FROM lac_tasks WHERE id = :id;" -v id="$1"; }

sq1 'SELECT 1' >/dev/null 2>&1 || { echo "✗ set LAC_DSN to a scratch database first" >&2; exit 3; }
[ -n "$(sq1 "SELECT to_regprocedure('lac_claimable(integer,text)');" 2>/dev/null)" ] \
  || { echo "✗ apply schema/002_fleet.sql first (./install.sh does it)" >&2; exit 3; }

say "1. Queue a job that takes a while"
run 'ctask add demo "demo-long job" "sleep 120" 1'
ID="$(sq1 "INSERT INTO lac_tasks(title, detail, lane_tag, priority, raised_by)
           VALUES ('demo-long job', 'sleep 120; echo finished', 'demo', 1, :'me') RETURNING id;" -v me="$LAC_NAME")"
note "task #$ID is open"
pause

say "2. Start a worker. It claims the job and starts working."
run 'lac work --lanes demo'
LAC_NAME=worker-a lac work --lanes demo >"$LAC_STATE_DIR/a.log" 2>&1 &
WPID=$!
for _ in $(seq 1 20); do
  [ "$(sq1 "SELECT state FROM lac_tasks WHERE id = :id;" -v id="$ID")" = "claimed" ] && break
  sleep 0.5
done
printf '  %s#%s → %s%s\n' "$G" "$ID" "$(state "$ID")" "$X"
pause

say "3. Kill the worker outright. No cleanup, no warning — like a power cut."
run "kill -9 $WPID"
pkill -9 -P "$WPID" 2>/dev/null || true
kill -9 "$WPID" 2>/dev/null || true
wait "$WPID" 2>/dev/null || true
printf '  %s#%s → %s%s\n' "$R" "$ID" "$(state "$ID")" "$X"
note "the claim is orphaned: a dead agent still 'holds' the work"
note "this is where most setups quietly lose the task"
pause

say "4. The keeper notices the heartbeat stopped and releases it"
run 'tasks/lac-keeper.sh          # runs from cron every 5 minutes'
LAC_NAME=keeper LAC_LEASE_MIN=0 LAC_STATE_DIR="$LAC_STATE_DIR/k" \
  bash "$REPO/tasks/lac-keeper.sh" >/dev/null 2>&1
printf '  %s#%s → %s%s\n' "$Y" "$ID" "$(state "$ID")" "$X"
note "back in the queue, owner cleared — available to anyone"
pause

say "5. A different worker — on any machine — picks it up and finishes it"
sq1 "UPDATE lac_tasks SET detail='echo completed by the second worker' WHERE id = :id;" -v id="$ID" >/dev/null
run 'lac work --lanes demo --once      # on another box'
LAC_NAME=worker-b lac work --lanes demo --once >"$LAC_STATE_DIR/b.log" 2>&1
printf '  %s#%s → %s%s\n' "$G" "$ID" "$(state "$ID")" "$X"
printf '  %sresult: %s%s\n' "$G" "$(sq1 "SELECT result FROM lac_tasks WHERE id = :id;" -v id="$ID")" "$X"

say "That's the guarantee"
cat <<EOF
  The work outlived the agent doing it. Nobody had to notice, retry it by hand,
  or find it later in a dead session's scrollback.

  A task is a row with a lease. If the holder stops heartbeating — crash, power
  cut, closed laptop — the keeper puts it back and the next worker takes it.

  ${DIM}docs/ARCHITECTURE.md — the task lifecycle
  docs/COSTS.md        — budgets that stop work instead of overspending${X}

EOF
