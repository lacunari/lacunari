#!/usr/bin/env bash
# tests/core.sh — the bus, the queue, identity, the keeper, the drainer.
# Run via tests/run-all.sh (which provides LAC_TEST_DSN and REPO).
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_core)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN"
export LAC_NAME="tester"
export LAC_STATE_DIR; LAC_STATE_DIR="$(mktemp -d)"
export PATH="$REPO/bus:$REPO/tasks:$REPO/identity:$REPO/bin:$REPO/rules:$REPO/orchestrator:$REPO/pods:$REPO/observability:$PATH"
trap 'rm -rf "$LAC_STATE_DIR"' EXIT

q() { psql "$DSN" -tAqc "$1"; }

suite "SCHEMA"
ok  "core schema is idempotent" psql "$DSN" -q -f "$REPO/schema/core.sql"
# Named, not counted: a count assertion breaks on every migration and tells you
# nothing about WHICH table is missing.
eq  "every expected table exists" "" "$(q "
      SELECT string_agg(t, ', ') FROM unnest(ARRAY[
        'lac_messages','lac_tasks','lac_agents','lac_agent_status',
        'lac_decisions','lac_pods','lac_pod_members','lac_costs',
        'lac_budgets','lac_policies','lac_observations']) t
       WHERE to_regclass('public.' || t) IS NULL;")"

suite "BUS"
ok       "csend posts"           csend "#general" "hello world"
contains "cread shows it"        "hello world" "$(cread)"
contains "channel filter works"  "hello world" "$(cread '#general')"
csend "#other" "elsewhere" >/dev/null
not_contains "channel filter excludes" "elsewhere" "$(cread '#general')"
not_contains "since-id filters out older messages" "hello world" "$(cread '#general' 99999)"
contains "cwho lists the sender"  "tester" "$(cwho 60)"

suite "STRUCTURED FINDINGS ON THE BUS"
ok "plain chat is unaffected" csend "#general" "just talking, nothing structured"
eq "and is not a finding" "0" "$(q "SELECT count(*) FROM lac_messages WHERE msg='just talking, nothing structured' AND is_finding;")"

ok "a finding with file and severity" \
   csend "#getv" --file "src/game/bg.c" --severity critical "double-swap on concurrent regen"
eq "is_finding is set"  "1" "$(q "SELECT is_finding::int FROM lac_messages WHERE msg LIKE 'double-swap%';")"
eq "file is recorded"   "src/game/bg.c" "$(q "SELECT file FROM lac_messages WHERE msg LIKE 'double-swap%';")"
eq "severity is recorded" "critical" "$(q "SELECT severity FROM lac_messages WHERE msg LIKE 'double-swap%';")"

ok "a bare --finding with no file or severity" csend "#getv" --finding "a conceptual finding, no file"
eq "still counts as a finding" "1" "$(q "SELECT is_finding::int FROM lac_messages WHERE msg LIKE 'a conceptual%';")"

deny "an unknown severity is rejected" csend "#getv" --severity nonsense "x"

contains "cread --findings shows the structured ones" "double-swap" "$(cread --findings)"
not_contains "cread --findings excludes plain chat" "just talking" "$(cread --findings)"
contains "cread --file filters by file" "double-swap" "$(cread --file src/game/bg.c)"
not_contains "and excludes the fileless finding" "a conceptual finding" "$(cread --file src/game/bg.c)"
contains "cread --severity warn also returns critical" "double-swap" "$(cread --severity warn)"

eq "lac_v_bus_findings lists it"  "1" "$(q "SELECT count(*) FROM lac_v_bus_findings WHERE file='src/game/bg.c';")"
# The view's own ordering (no ORDER BY override needed) puts critical first,
# ahead of the fileless finding which has no severity at all.
eq "and orders critical first"    "double-swap on concurrent regen" "$(q "SELECT msg FROM lac_v_bus_findings LIMIT 1;")"

suite "A CLI NEWER THAN THE DEPLOYED SCHEMA DEGRADES CLEARLY, NOT RAW"

# Build a database applied only through 020 — the exact shape of a fleet that
# pulled a newer lac but hasn't re-run migrations yet. Plain chat must survive
# this; only the columns 023 adds should ever be the reason something fails,
# and it should say so rather than hand back a raw Postgres column error.
BEHIND_ADMIN="${LAC_TEST_DSN%/*}"
psql "$LAC_TEST_DSN" -qc "DROP DATABASE IF EXISTS lac_test_behind;" >/dev/null 2>&1
psql "$LAC_TEST_DSN" -qc "CREATE DATABASE lac_test_behind;" >/dev/null 2>&1
BEHIND_DSN="$BEHIND_ADMIN/lac_test_behind"
for f in core.sql 002_fleet.sql 003_scale.sql 004_reconcile.sql 005_effort.sql \
         006_integrate.sql 007_provenance.sql 008_library.sql 009_federation.sql \
         010_facets.sql 011_web.sql 012_goals.sql 013_code.sql 014_withdraw.sql \
         015_lines.sql 016_locks.sql 017_forks.sql 018_changes.sql 019_merge.sql \
         020_land_locks.sql; do
  _apply "$BEHIND_DSN" "$REPO/schema/$f" || { echo "✗ setup: $f failed to apply" >&2; exit 1; }
done

SAVED_DSN="$LAC_DSN"; export LAC_DSN="$BEHIND_DSN"
ok "plain csend still works on a behind schema" csend "#general" "hello, this should still work"
contains "plain cread still works" "hello, this should still work" "$(cread)"
shell_ok "plain cread --json still works" "cread --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
deny "structured csend fails instead of crashing" csend "#getv" --file "src/bg.c" --severity critical "broke"
OUT="$(csend "#getv" --file "src/bg.c" --severity critical "broke" 2>&1 || true)"
contains "and names the actual migration to run" "023_bus_findings.sql" "$OUT"
not_contains "never a raw postgres column error" "column \"is_finding\" does not exist" "$OUT"
deny "cread --findings fails the same clear way" cread --findings
DOC="$(lac doctor 2>&1)"
contains "lac doctor sees the gap too" "bus findings (023_bus_findings.sql)" "$DOC"
contains "and reports what this CLI ships" "CLI ships" "$DOC"

for f in 021_goal_kind.sql 022_path_claims.sql 023_bus_findings.sql \
         024_validated_attestations.sql 025_finding_contradictions.sql; do
  _apply "$BEHIND_DSN" "$REPO/schema/$f" || { echo "✗ setup: $f failed to apply" >&2; exit 1; }
done
ok "structured csend works once the schema catches up" \
   csend "#getv" --file "src/bg.c" --severity critical "broke"
contains "doctor reads all installed once caught up" "all installed" "$(lac doctor 2>&1)"
export LAC_DSN="$SAVED_DSN"

suite "TASK QUEUE"
out="$(ctask add research "first task" "some detail" 3)"
contains "ctask add reports an id" "#1" "$out"
contains "ctask list shows it"     "first task" "$(ctask list)"
contains "lane filter works"       "first task" "$(ctask list research)"
eq  "wrong lane is empty"          "" "$(ctask list nosuchlane | grep -c 'first task' | tr -d ' ' | sed 's/^0$//')"
ok       "claim succeeds"          ctask claim 1
deny     "double claim refused"    ctask claim 1
contains "double claim explains"   "not claimable" "$(ctask claim 1 2>&1)"
ok       "heartbeat works"         ctask beat 1
ok       "done works"              ctask "done" 1 "the result"
eq  "result was recorded"          "the result" "$(q "SELECT result FROM lac_tasks WHERE id=1;")"
deny     "cannot re-finish"        ctask "done" 1
ctask add ops "blocked one" "d" 2 >/dev/null
ok       "block works"             ctask block 2 "waiting on a human"
eq  "blocker recorded"             "waiting on a human" "$(q "SELECT blocker FROM lac_tasks WHERE id=2;")"
deny     "claim of missing task"   ctask claim 99999
contains "missing task explains"   "does not exist" "$(ctask claim 99999 2>&1)"
deny     "non-numeric id rejected" ctask claim abc

suite "IDENTITY"
ok       "register an agent"       cagent register bot-1 --owner tester --role researcher --perms "research,docs"
ok       "permitted lane allowed"  cperm bot-1 research -q
deny     "other lane denied"       cperm bot-1 deploy -q
deny     "unknown agent denied"    cperm ghost research -q
ok       "revoke"                  cagent revoke bot-1
deny     "revoked agent denied"    cperm bot-1 research -q
contains "cwho shows the role"     "researcher" "$(cagent register tester --owner me --role researcher --perms '*' >/dev/null; cwho 60)"

suite "POLICY GATE"
ok       "allow rule exits 0"      crule check deploy-fix
shell_ok "ask rule exits 2"        "crule check money-transfer; [ \$? -eq 2 ]"
shell_ok "unknown falls back to ask" "crule check wat-is-this; [ \$? -eq 2 ]"

suite "SQL INJECTION"
# Each of these would have executed as SQL under the original string-splicing.
csend "#general" 'pwn$m$, $c$general$c$); DROP TABLE lac_tasks; --' >/dev/null 2>&1
ctask add "lane'; DROP TABLE lac_agents; --" "title'; DELETE FROM lac_tasks; --" "d" 5 >/dev/null 2>&1
LAC_NAME="evil'; DROP TABLE lac_messages; --" csend "#general" "spoof" >/dev/null 2>&1
cread "#general'; DROP TABLE lac_tasks; --" >/dev/null 2>&1
eq  "no table was dropped"         "" "$(q "
      SELECT string_agg(t, ', ') FROM unnest(ARRAY[
        'lac_messages','lac_tasks','lac_agents','lac_costs','lac_policies']) t
       WHERE to_regclass('public.' || t) IS NULL;")"
eq  "payload stored as data"       "1" "$(q "SELECT count(*) FROM lac_messages WHERE msg LIKE '%DROP TABLE lac_tasks%';")"

suite "KEEPER"
q "UPDATE lac_tasks SET state='claimed', owner='ghost', claimed_at=now()-interval '2 hours', heartbeat_at=now()-interval '2 hours' WHERE id=2;" >/dev/null
q "UPDATE lac_tasks SET state='claimed' WHERE id=2;" >/dev/null
ok  "keeper runs clean" bash "$REPO/tasks/lac-keeper.sh"
eq  "stale claim released" "open" "$(q "SELECT state FROM lac_tasks WHERE id=2;")"
eq  "owner cleared"        ""     "$(q "SELECT COALESCE(owner,'') FROM lac_tasks WHERE id=2;")"
shell_ok "keeper wrote a health line" "grep -q 'open=' '$LAC_STATE_DIR/keeper.log'"
# Second run must dedupe rather than repeat the nag — the 172-nags lesson.
bash "$REPO/tasks/lac-keeper.sh"
before="$(q "SELECT count(*) FROM lac_messages WHERE sender='lac-keeper';")"
bash "$REPO/tasks/lac-keeper.sh"
eq  "nag is deduplicated" "$before" "$(q "SELECT count(*) FROM lac_messages WHERE sender='lac-keeper';")"

suite "DRAINER"
export LAC_DRAIN_LANE=auto
shell_deny "refuses without an executor" "LAC_EXECUTOR= bash '$REPO/tasks/lac-drain.sh'"
export LAC_EXECUTOR="$REPO/executors/shell"
ok  "empty lane is a silent no-op" bash "$REPO/tasks/lac-drain.sh"
ctask add auto "run me" 'echo "executor ran"' 1 >/dev/null
ID="$(q "SELECT id FROM lac_tasks WHERE title='run me';")"
ok  "drains a task" bash "$REPO/tasks/lac-drain.sh"
eq  "task marked done" "done" "$(q "SELECT state FROM lac_tasks WHERE id=$ID;")"
contains "output captured as result" "executor ran" "$(q "SELECT result FROM lac_tasks WHERE id=$ID;")"
ctask add auto "fail me" 'echo starting; exit 9' 1 >/dev/null
FID="$(q "SELECT id FROM lac_tasks WHERE title='fail me';")"
bash "$REPO/tasks/lac-drain.sh"
eq  "failure blocks, never vanishes" "blocked" "$(q "SELECT state FROM lac_tasks WHERE id=$FID;")"
contains "blocker records the error"  "rc=9" "$(q "SELECT blocker FROM lac_tasks WHERE id=$FID;")"

suite "ORCHESTRATOR"
contains "cbuild plans without writing" "5 tasks" "$(cbuild 'a test goal')"
before="$(q "SELECT count(*) FROM lac_tasks;")"
cbuild "a test goal" >/dev/null
eq  "plan really wrote nothing" "$before" "$(q "SELECT count(*) FROM lac_tasks;")"
ok  "cbuild run files tasks" cbuild run "a test goal" --yes
shell_ok "tasks were created" "[ \"\$(psql '$DSN' -tAqc \"SELECT count(*) FROM lac_tasks;\")\" -gt $before ]"
not_contains "slug has no spaces" " " "$(q "SELECT agent_name FROM lac_agents WHERE agent_name LIKE 'bld-%' LIMIT 1;")"

suite "CLI COMPLETENESS"
ctask add backend "assignable" "d" 4 >/dev/null
AID="$(q "SELECT id FROM lac_tasks WHERE title='assignable';")"
ok       "assign"              ctask assign "$AID" someone-else
eq  "owner changed"            "someone-else" "$(q "SELECT owner FROM lac_tasks WHERE id=$AID;")"
ok       "prio"                ctask prio "$AID" 1
eq  "priority changed"         "1" "$(q "SELECT priority FROM lac_tasks WHERE id=$AID;")"
ok       "block then reopen"   ctask block "$AID" "stuck"
ok       "reopen"              ctask reopen "$AID"
eq  "reopened is open"         "open" "$(q "SELECT state FROM lac_tasks WHERE id=$AID;")"
eq  "reopen clears blocker"    ""     "$(q "SELECT COALESCE(blocker,'') FROM lac_tasks WHERE id=$AID;")"
deny     "reopen an open task" ctask reopen "$AID"
contains "search finds it"     "assignable" "$(ctask search assignable)"
not_contains "search misses others" "assignable" "$(ctask search zzznotpresent)"
ctask add ops "mine-test" "d" 3 >/dev/null
MID="$(q "SELECT id FROM lac_tasks WHERE title='mine-test';")"
ctask claim "$MID" >/dev/null
contains "mine lists my claims" "mine-test" "$(ctask mine)"

suite "JSON OUTPUT"
shell_ok "ctask list --json parses"  "ctask list --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
shell_ok "ctask show --json parses"  "ctask show $MID --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
shell_ok "ctask mine --json parses"  "ctask mine --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
shell_ok "cread --json parses"       "cread --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
shell_ok "cask list --json parses"   "cask list --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
shell_ok "json types survive"        "ctask show $MID --json | python3 -c 'import json,sys; d=json.load(sys.stdin)[0]; assert isinstance(d[\"priority\"], int); assert d[\"done_at\"] is None'"
shell_ok "empty result is []"        "[ \"\$(ctask search zzznotpresent --json)\" = '[]' ]"

suite "VIEWS AND BOARD"
ok  "views apply" psql "$DSN" -q -f "$REPO/schema/views.sql"
eq  "every reporting view exists" "" "$(q "
      SELECT string_agg(v, ', ') FROM unnest(ARRAY[
        'lac_v_board','lac_v_lanes','lac_v_presence','lac_v_inbox',
        'lac_v_activity','lac_v_tree']) v
       WHERE to_regclass('public.' || v) IS NULL;")"
shell_ok "cwho --json uses the view" "cwho --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
ok  "cboard --once renders" env NO_COLOR=1 "$REPO/bin/cboard" --once
shell_ok "cboard --json parses"      "'$REPO/bin/cboard' --json | python3 -c 'import json,sys; d=json.load(sys.stdin)[0]; assert set(d)>= {\"lanes\",\"tasks\",\"presence\",\"inbox\"}'"
# is_stale must actually fire — it silently never did when compared as t/f
q "UPDATE lac_tasks SET state='claimed', owner='ghost', claimed_at=now()-interval '2 hours', heartbeat_at=now()-interval '2 hours' WHERE id=$MID;" >/dev/null
eq  "is_stale detects a silent claim" "t" "$(q "SELECT is_stale FROM lac_v_board WHERE id=$MID;")"
contains "cboard shows it as stale" "stale" "$(NO_COLOR=1 "$REPO/bin/cboard" --once)"
contains "inbox includes blocked work" "blocked-task" "$("$REPO/bin/lac" inbox)"

suite "LAC DISPATCHER"
ok       "lac doctor runs"    "$REPO/bin/lac" doctor
contains "doctor reports the schema" "tables" "$("$REPO/bin/lac" doctor)"
contains "doctor warns on cron" "keeper" "$("$REPO/bin/lac" doctor)"
contains "lac task dispatches" "assignable" "$("$REPO/bin/lac" task list)"

suite "DECISIONS"
ok       "cask raises one"      cask "approve this?" "detail" 5
contains "it is listed"         "approve this?" "$(cask list)"
ok       "cresolve answers it"  cresolve 1 "yes, go ahead"
eq  "answer recorded"           "yes, go ahead" "$(q "SELECT answer FROM lac_decisions WHERE id=1;")"
not_contains "resolved leaves the queue" "approve this?" "$(cask list)"

report
