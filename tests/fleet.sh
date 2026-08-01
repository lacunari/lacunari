#!/usr/bin/env bash
# tests/fleet.sh — dependencies, capabilities, budgets, and the worker.
# Run via tests/run-all.sh.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_fleet)" || { echo "✗ could not create the test database" >&2; exit 1; }
psql "$DSN" -q -f "$REPO/schema/002_fleet.sql" >/dev/null 2>&1 || { echo "✗ fleet schema failed" >&2; exit 1; }
psql "$DSN" -q -f "$REPO/schema/views.sql"     >/dev/null 2>&1 || true

export LAC_DSN="$DSN" LAC_NAME="w1"
export LAC_STATE_DIR; LAC_STATE_DIR="$(mktemp -d)"
export LAC_EXECUTOR="$REPO/executors/shell"
export PATH="$REPO/bin:$REPO/tasks:$REPO/bus:$REPO/identity:$REPO/observability:$PATH"
trap 'rm -rf "$LAC_STATE_DIR"' EXIT

q() { psql "$DSN" -tAqc "$1"; }
reset() { q "DELETE FROM lac_tasks; DELETE FROM lac_costs; DELETE FROM lac_budgets;
             ALTER SEQUENCE lac_tasks_id_seq RESTART WITH 1;" >/dev/null; }

suite "FLEET SCHEMA"
ok "fleet schema is idempotent" psql "$DSN" -q -f "$REPO/schema/002_fleet.sql"
eq "cost + budget tables exist" "2" \
   "$(q "SELECT count(*) FROM pg_tables WHERE tablename IN ('lac_costs','lac_budgets');")"

suite "DEPENDENCIES"
reset
ctask add build "one"   'echo 1' 1 >/dev/null
ctask add build "two"   'echo 2' 2 >/dev/null
ctask add build "three" 'echo 3' 3 >/dev/null
ok       "set a dependency"        ctask dep 2 needs 1
ok       "chain another"           ctask dep 3 needs 2
eq  "deps unmet while #1 is open"  "f" "$(q "SELECT lac_deps_met(2);")"
deny     "gated task cannot be claimed" ctask claim 2
contains "refusal names the blocker"    "waiting on task(s): 1" "$(ctask claim 2 2>&1)"
contains "ready shows only the head"    "one"  "$(ctask ready)"
not_contains "ready hides gated work"   "two"  "$(ctask ready)"
ctask claim 1 >/dev/null; ctask "done" 1 >/dev/null
eq  "deps met once #1 is done"     "t" "$(q "SELECT lac_deps_met(2);")"
ok       "now claimable"           ctask claim 2
deny     "self-dependency refused" psql "$DSN" -qc "UPDATE lac_tasks SET depends_on='{3}' WHERE id=3;"
q "UPDATE lac_tasks SET depends_on='{2}' WHERE id=3;" >/dev/null
deny     "cycle refused"           psql "$DSN" -qc "UPDATE lac_tasks SET depends_on='{3}' WHERE id=2;"
ok       "clear dependencies"      ctask dep 3 clear
eq  "cleared"                      "{}" "$(q "SELECT depends_on FROM lac_tasks WHERE id=3;")"

suite "CAPABILITIES"
reset
ctask add gpu "train" 'echo trained' 1 >/dev/null
q "UPDATE lac_tasks SET requires='{gpu}' WHERE id=1;" >/dev/null
cagent register w1 --owner t --perms '*' >/dev/null
deny     "no capability, no claim"  ctask claim 1
contains "refusal names the capability" "requires capabilities" "$(ctask claim 1 2>&1)"
cagent register w1 --owner t --perms '*' --caps 'gpu,docker' >/dev/null
ok       "with the capability, claim works" ctask claim 1
eq  "caps recorded" "t" "$(q "SELECT 'gpu' = ANY(capabilities) FROM lac_agents WHERE agent_name='w1';")"

suite "WORKER"
reset
ctask add auto "a" 'echo did-a' 1 >/dev/null
ctask add auto "b" 'echo did-b' 2 >/dev/null
ctask dep 2 needs 1 >/dev/null
ok  "worker drains a dependency chain in order" lac work --lanes auto --once
eq  "both finished"      "2"       "$(q "SELECT count(*) FROM lac_tasks WHERE state='done';")"
eq  "first result kept"  "did-a"   "$(q "SELECT result FROM lac_tasks WHERE id=1;")"
eq  "second ran after"   "did-b"   "$(q "SELECT result FROM lac_tasks WHERE id=2;")"
shell_ok "second finished after the first" \
  "[ \"\$(psql '$DSN' -tAqc 'SELECT (SELECT done_at FROM lac_tasks WHERE id=2) > (SELECT done_at FROM lac_tasks WHERE id=1);')\" = t ]"

reset
ctask add auto "fails" 'exit 7' 1 >/dev/null
lac work --lanes auto --once >/dev/null 2>&1
eq  "a failing task blocks, never vanishes" "blocked" "$(q "SELECT state FROM lac_tasks WHERE id=1;")"
contains "blocker records the code" "rc=7" "$(q "SELECT blocker FROM lac_tasks WHERE id=1;")"

reset
ok "empty lane exits quietly" lac work --lanes nothing --once
ctask add auto "dry" 'echo x' 1 >/dev/null
contains "dry run shows what it would take" "dry" "$(lac work --lanes auto --dry-run)"
eq  "dry run claimed nothing" "open" "$(q "SELECT state FROM lac_tasks WHERE id=1;")"

# The heartbeat's sleep must not hold the worker's stdout, or a piped run hangs
# for a full heartbeat interval after the work is already done.
reset
ctask add auto "quick" 'echo fast' 1 >/dev/null
START="$(date +%s)"
lac work --lanes auto --once 2>&1 | tail -1 >/dev/null
ELAPSED=$(( $(date +%s) - START ))
shell_ok "a piped worker exits promptly (${ELAPSED}s)" "[ $ELAPSED -lt 20 ]"

suite "CRASH RECOVERY"
reset
ctask add auto "long" 'sleep 120' 1 >/dev/null
lac work --lanes auto >/dev/null 2>&1 &
WPID=$!
sleep 3
eq "claimed by the worker" "claimed" "$(q "SELECT state FROM lac_tasks WHERE id=1;")"
pkill -9 -P "$WPID" 2>/dev/null || true
kill -9 "$WPID" 2>/dev/null || true
wait "$WPID" 2>/dev/null || true
eq "claim is orphaned by a hard kill" "claimed" "$(q "SELECT state FROM lac_tasks WHERE id=1;")"
LAC_NAME=keeper LAC_LEASE_MIN=0 LAC_STATE_DIR="$LAC_STATE_DIR/k" bash "$REPO/tasks/lac-keeper.sh" >/dev/null 2>&1
eq "the keeper recovers it"  "open" "$(q "SELECT state FROM lac_tasks WHERE id=1;")"
eq "and clears the owner"    ""     "$(q "SELECT COALESCE(owner,'') FROM lac_tasks WHERE id=1;")"
q "UPDATE lac_tasks SET detail='echo recovered' WHERE id=1;" >/dev/null
LAC_NAME=w2 lac work --lanes auto --once >/dev/null 2>&1
eq "another worker completes it" "recovered" "$(q "SELECT result FROM lac_tasks WHERE id=1;")"
eq "credited to the second worker" "w2" "$(q "SELECT owner FROM lac_tasks WHERE id=1;")"

suite "COST AND BUDGET"
reset
ok       "set a budget"     lac spend budget lane:pricey 1.00
contains "budget is listed" "lane:pricey" "$(lac spend budget)"
ctask add pricey "x" 'echo x' 1 >/dev/null
ctask add pricey "y" 'echo y' 2 >/dev/null
lac work --lanes pricey --once --max 1 >/dev/null 2>&1
eq  "work runs while under budget" "1" "$(q "SELECT count(*) FROM lac_tasks WHERE state='done';")"
q "INSERT INTO lac_costs(task_id,agent,lane,model,cost_micros) VALUES (1,'w1','pricey','sonnet',1500000);" >/dev/null
eq  "spend is recorded"   "1.500000" "$(q "SELECT (lac_spent_today('lane:pricey')/1000000.0)::numeric(10,6);")"
eq  "budget reads as exceeded" "1" "$(q "SELECT count(*) FROM lac_budget_exceeded('w1','pricey');")"
lac work --lanes pricey --once >/dev/null 2>&1
eq  "worker refuses to exceed the cap" "open" "$(q "SELECT state FROM lac_tasks WHERE id=2;")"
lac spend budget lane:pricey 10.00 >/dev/null
lac work --lanes pricey --once >/dev/null 2>&1
eq  "raising the cap resumes work" "done" "$(q "SELECT state FROM lac_tasks WHERE id=2;")"
contains "spend report shows the lane" "pricey" "$(lac spend --by lane)"
shell_ok "spend --json parses" "lac spend --by agent --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
ok       "remove a budget"  lac spend budget lane:pricey off

suite "BOARD SHOWS DEPENDENCIES"
reset
ctask add build "head" d 1 >/dev/null
ctask add build "tail" d 2 >/dev/null
ctask dep 2 needs 1 >/dev/null
eq "view reports what a task waits on" "{1}" "$(q "SELECT waiting_on FROM lac_v_board WHERE id=2;")"
eq "and that it is gated"              "t"   "$(q "SELECT is_gated FROM lac_v_board WHERE id=2;")"
eq "the head is not gated"             "f"   "$(q "SELECT is_gated FROM lac_v_board WHERE id=1;")"

suite "DIGEST AND REPLAY"
reset
ctask add auto "shipped thing" 'echo shipped' 1 >/dev/null
ctask add auto "broken thing" 'exit 5' 1 >/dev/null
lac work --lanes auto --once >/dev/null 2>&1
cask "approve something?" "detail here" 1 >/dev/null
q "INSERT INTO lac_costs(task_id,agent,lane,model,cost_micros) VALUES (1,'w1','auto','haiku',12345);" >/dev/null
DIGEST="$(lac digest --hours 24)"
contains "digest counts what shipped"   "1 shipped"        "$DIGEST"
contains "digest lists the shipped task" "shipped thing"   "$DIGEST"
contains "digest surfaces blocked work"  "broken thing"    "$DIGEST"
contains "digest surfaces the decision"  "approve something?" "$DIGEST"
contains "digest reports spend"          "0.01"            "$DIGEST"
shell_ok "digest --json parses" "lac digest --json | python3 -c 'import json,sys; json.load(sys.stdin)'"

# The DEPARTMENTS block only renders when a task TREE exists, so running the
# digest without one exercised the command but not that branch — which is where
# a formatting bug sat unnoticed until a soak install printed it at 06:30.
q "INSERT INTO lac_tasks(title, detail, lane_tag, priority, raised_by, state)
   VALUES ('a department','root','auto',3,'w1','open');" >/dev/null
DEPT="$(q "SELECT id FROM lac_tasks WHERE title='a department';")"
q "INSERT INTO lac_tasks(title, detail, lane_tag, priority, raised_by, state, parent_id)
   VALUES ('child work','under it','auto',3,'w1','done',$DEPT);" >/dev/null
DIGEST="$(lac digest --hours 24)"
contains "digest rolls up departments" "DEPARTMENTS"   "$DIGEST"
contains "and names the department"    "a department"  "$DIGEST"
# The actual bug: SQL reaching psql is not printf, so '%%' printed literally.
not_contains "with a single percent sign" "%%"         "$DIGEST"

REPLAY="$(lac replay 1)"
contains "replay shows the task"      "shipped thing" "$REPLAY"
contains "replay shows a timeline"    "raised by"     "$REPLAY"
contains "replay shows cost"          "haiku"         "$REPLAY"
deny     "replay of a missing task"   lac replay 99999
shell_ok "replay --json parses" "lac replay 1 --json | python3 -c 'import json,sys; json.load(sys.stdin)'"

suite "CRASH DEMO"
ok "the demo runs green end to end" env NO_COLOR=1 LAC_DEMO_PAUSE=0 bash "$REPO/demo/crash-recovery.sh"

report
