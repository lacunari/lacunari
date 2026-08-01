#!/usr/bin/env bash
# tests/reconcile.sh — the control loop, and human time as a budgeted cost.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_rec)" || { echo "✗ could not create the test database" >&2; exit 1; }
psql "$DSN" -q -f "$REPO/schema/views.sql" >/dev/null 2>&1 || true
export LAC_DSN="$DSN" LAC_NAME="ops"
export LAC_STATE_DIR; LAC_STATE_DIR="$(mktemp -d)"
export LAC_EXECUTOR="$REPO/executors/shell"
export PATH="$REPO/bin:$REPO/tasks:$REPO/bus:$REPO/identity:$PATH"
STATE="$LAC_STATE_DIR/component"
trap 'rm -rf "$LAC_STATE_DIR"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

suite "RECONCILIATION"
echo healthy > "$STATE"
ok "declare a policy" lac reconcile add cert \
     --component "api TLS" --intent "certificate has 30+ days left" \
     --observer "[ \"\$(cat $STATE)\" = healthy ] || { echo 'expires in 4 days'; exit 1; }" \
     --every 1 --priority 2
eq "compliant raises nothing" "0" "$(lac reconcile --all >/dev/null; q "SELECT count(*) FROM lac_tasks;")"
eq "and records an observation" "ok" "$(q "SELECT status FROM lac_observations ORDER BY id DESC LIMIT 1;")"

echo expiring > "$STATE"
lac reconcile --all >/dev/null
eq "drift raises exactly one task" "1" "$(q "SELECT count(*) FROM lac_tasks WHERE policy_id IS NOT NULL;")"
contains "the task explains the gap" "expires in 4 days" "$(q "SELECT detail FROM lac_tasks WHERE policy_id IS NOT NULL;")"
eq "it lands in the declared lane" "maintenance" "$(q "SELECT lane_tag FROM lac_tasks WHERE policy_id IS NOT NULL;")"

# The whole reason this exists instead of cron.
for _ in 1 2 3 4 5 6 7 8; do lac reconcile --all >/dev/null; done
eq "repeated runs never duplicate" "1" "$(q "SELECT count(*) FROM lac_tasks WHERE policy_id IS NOT NULL;")"
contains "and it says so" "already raised" "$(lac reconcile --all)"

# "I could not check" must never be read as "it is fine".
q "UPDATE lac_policies SET observer='echo unreachable; exit 2' WHERE name='cert';" >/dev/null
lac reconcile --all >/dev/null
eq "unknown records as unknown" "unknown" "$(q "SELECT status FROM lac_observations ORDER BY id DESC LIMIT 1;")"
eq "unknown does NOT withdraw the task" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE policy_id IS NOT NULL AND state <> 'done';")"
q "UPDATE lac_policies SET observer='sleep 30' WHERE name='cert';" >/dev/null
LAC_OBSERVER_TIMEOUT=2 lac reconcile --all >/dev/null
eq "a timeout is unknown too" "unknown" "$(q "SELECT status FROM lac_observations ORDER BY id DESC LIMIT 1;")"
eq "and still does not withdraw" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE policy_id IS NOT NULL AND state <> 'done';")"

# Repair withdraws the task by itself.
q "UPDATE lac_policies SET observer='[ \"\$(cat $STATE)\" = healthy ] || exit 1' WHERE name='cert';" >/dev/null
echo healthy > "$STATE"
lac reconcile --all >/dev/null
eq "repair withdraws the task" "done" "$(q "SELECT state FROM lac_tasks WHERE policy_id IS NOT NULL;")"
contains "and says why" "withdrawn by reconciliation" "$(q "SELECT result FROM lac_tasks WHERE policy_id IS NOT NULL;")"

# Cooldown stops a flapping observer producing a task storm.
echo expiring > "$STATE"
lac reconcile --all >/dev/null
eq "cooldown suppresses an immediate re-raise" "1" "$(q "SELECT count(*) FROM lac_tasks WHERE policy_id IS NOT NULL;")"
contains "and distinguishes that from a live task" "cooldown" "$(lac reconcile --all)"
q "UPDATE lac_policies SET cooldown_sec = 0 WHERE name='cert';" >/dev/null
lac reconcile --all >/dev/null
eq "past the cooldown it raises again" "2" "$(q "SELECT count(*) FROM lac_tasks WHERE policy_id IS NOT NULL;")"

contains "status shows drift" "cert" "$(lac reconcile status)"
ok "disable"  lac reconcile disable cert
eq "a disabled policy is not checked" "nothing due" "$(lac reconcile --all)"
ok "enable"   lac reconcile enable cert
ok "drop"     lac reconcile drop cert
eq "dropping takes its observations" "0" "$(q "SELECT count(*) FROM lac_observations;")"

suite "HUMAN TIME AS COST"
q "DELETE FROM lac_tasks; DELETE FROM lac_costs; DELETE FROM lac_budgets;
   ALTER SEQUENCE lac_tasks_id_seq RESTART WITH 1;" >/dev/null
ctask add design "Design review" "echo x" 1 >/dev/null
ok       "log time with a rate"    lac spend time 1 90 150
ok       "log time without a rate" lac spend time 1 30
deny     "reject a bad task"       lac spend time 9999 10
deny     "reject bad minutes"      lac spend time 1 abc
eq  "minutes accumulate"  "120.00" "$(q "SELECT sum(minutes) FROM lac_costs;")"
eq  "labour is valued"    "225.00" "$(q "SELECT round(sum(minutes/60.0*COALESCE(rate_micros,0)/1000000.0),2) FROM lac_costs;")"
contains "true cost combines both" "labour_cost" "$(lac spend --by true)"
q "INSERT INTO lac_costs(task_id,agent,lane,cost_micros) VALUES (1,'bot','design',250000);" >/dev/null
contains "footer reports the all-in number" "all in" "$(lac spend --by true)"

# 120 minutes are already logged above, so cap at 3h to test both sides of it.
ok       "cap human time"          lac spend budget lane:design 3h
eq  "stored as minutes"   "180.00" "$(q "SELECT daily_minutes FROM lac_budgets WHERE scope='lane:design';")"
eq  "under the cap, work is allowed" "f" "$(q "SELECT lac_task_budget_blocked(1,'evan');")"
lac spend time 1 70 >/dev/null
eq  "at the cap, work is blocked"    "t" "$(q "SELECT lac_task_budget_blocked(1,'evan');")"
cagent register evan --owner evan --perms '*' >/dev/null
ctask add design "more" "echo y" 1 >/dev/null
LAC_NAME=evan lac work --lanes design --once >/dev/null 2>&1
eq  "a time budget stops the worker" "open" "$(q "SELECT state FROM lac_tasks WHERE title='more';")"
contains "the listing shows both axes" "time_cap" "$(lac spend budget)"
ok       "money and time can coexist" lac spend budget lane:design 5.00
eq  "both are stored" "f" "$(q "SELECT daily_micros IS NULL OR daily_minutes IS NULL FROM lac_budgets WHERE scope='lane:design';")"

report
