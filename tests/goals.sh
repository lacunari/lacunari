#!/usr/bin/env bash
# tests/goals.sh — objectives decomposed one frontier at a time.
#
# The properties that matter are the ones that stop a runaway: expansion is
# incremental, bounded by depth, stopped by budget BEFORE work is filed, and
# never applied to a node already marked as real work.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_goals)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

# A planner that always splits in two, so depth behaviour is observable without
# depending on what the offline planner happens to find in a corpus.
cat > "$W/splitter" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
echo '{"atomic":false,"subtasks":[{"title":"left branch","priority":3},{"title":"right branch","priority":3}]}'
EOF
# A planner that refuses: this node is real work.
cat > "$W/atomic" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
exit 1
EOF
# A planner that breaks.
cat > "$W/broken" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
echo 'not json at all'
exit 2
EOF
# A planner that returns junk with one good row in it.
cat > "$W/messy" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
echo '{"subtasks":[{"title":"a real one","priority":99,"requires":["gpu"]},{"nope":1},{"title":""}]}'
EOF
chmod +x "$W/splitter" "$W/atomic" "$W/broken" "$W/messy"

suite "A GOAL IS A TASK TREE"

ok "create a goal" lac goal add "Find the wreck" --criteria "Position within 1nm" --depth 3
GID="$(q "SELECT id FROM lac_goals WHERE title='Find the wreck';")"
eq "the goal exists"        "1"      "$(q "SELECT count(*) FROM lac_goals WHERE id=$GID;")"
eq "criteria were recorded" "1"      "$(q "SELECT cardinality(criteria) FROM lac_goals WHERE id=$GID;")"
# The root task IS the goal, so every existing mechanism — trees, budgets,
# rollups, the reaper — applies with no special cases.
eq "a root task was created" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$GID AND parent_id IS NULL;")"
eq "and the goal points at it" "1" \
   "$(q "SELECT (root_task_id IS NOT NULL)::int::text FROM lac_goals WHERE id=$GID;")"
eq "the root is on the frontier" "1" "$(q "SELECT count(*) FROM lac_v_frontier WHERE goal_id=$GID;")"

suite "EXPANSION IS INCREMENTAL"

ok "expand one round" lac goal plan "$GID" --planner "$W/splitter"
eq "one level was added"   "2" "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$GID AND parent_id IS NOT NULL;")"
# The point of progressive elaboration: ONE level, not the whole tree.
eq "and only one level"    "1" "$(q "SELECT max(cardinality(tree_path)) FROM lac_tasks WHERE goal_id=$GID;")"
eq "the parent is no longer frontier" "0" \
   "$(q "SELECT count(*) FROM lac_v_frontier f JOIN lac_tasks t ON t.id=f.task_id
          WHERE f.goal_id=$GID AND t.parent_id IS NULL;")"
eq "the children are"      "2" "$(q "SELECT count(*) FROM lac_v_frontier WHERE goal_id=$GID;")"

# Every expansion is on the record, or "why is Lacunari doing this?" has no
# answer — disqualifying for research and for any budget holder.
eq "the expansion was recorded" "1" "$(q "SELECT count(*) FROM lac_plans WHERE goal_id=$GID;")"
eq "with the planner named"     "splitter" "$(q "SELECT planner FROM lac_plans WHERE goal_id=$GID LIMIT 1;")"
eq "with what it was shown"     "1" \
   "$(q "SELECT (context IS NOT NULL AND length(context) > 50)::int::text FROM lac_plans WHERE goal_id=$GID LIMIT 1;")"
eq "and what it returned"       "1" \
   "$(q "SELECT (proposal IS NOT NULL)::int::text FROM lac_plans WHERE goal_id=$GID LIMIT 1;")"

suite "DEPTH IS A HARD STOP"

ok "expand repeatedly" lac goal plan "$GID" --rounds 10 --planner "$W/splitter"
eq "the depth cap held" "3" "$(q "SELECT max(cardinality(tree_path)) FROM lac_tasks WHERE goal_id=$GID;")"
eq "and the frontier is empty" "0" "$(q "SELECT count(*) FROM lac_v_frontier WHERE goal_id=$GID;")"
# 2 + 4 + 8 = 14 children under a binary splitter capped at depth 3.
eq "the tree is the expected size" "14" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$GID AND parent_id IS NOT NULL;")"
ok "expanding again is a no-op" lac goal plan "$GID" --planner "$W/splitter"
eq "nothing new was filed" "14" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$GID AND parent_id IS NOT NULL;")"

suite "A PLANNER MAY REFUSE"

ok "a second goal" lac goal add "Atomic work" --criteria "done" --depth 4
G2="$(q "SELECT id FROM lac_goals WHERE title='Atomic work';")"
ok "the planner says this IS the work" lac goal plan "$G2" --planner "$W/atomic"
eq "nothing was decomposed" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G2 AND parent_id IS NOT NULL;")"
eq "the node was marked atomic" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G2 AND atomic;")"
# An atomic node is real work and must never be revisited, however many times
# planning runs.
eq "and left the frontier" "0" "$(q "SELECT count(*) FROM lac_v_frontier WHERE goal_id=$G2;")"
ok "planning again leaves it alone" lac goal plan "$G2" --planner "$W/splitter"
eq "still atomic, still childless" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G2 AND parent_id IS NOT NULL;")"

suite "A BROKEN PLANNER FILES NOTHING"

ok "a third goal" lac goal add "Broken planner" --criteria "x" --depth 3
G3="$(q "SELECT id FROM lac_goals WHERE title='Broken planner';")"
ok "planning survives the failure" lac goal plan "$G3" --planner "$W/broken"
eq "no tasks were filed" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G3 AND parent_id IS NOT NULL;")"
# The failure is recorded rather than swallowed — a silent planner failure looks
# exactly like a goal with nothing to do.
eq "the failure was recorded" "1" \
   "$(q "SELECT count(*) FROM lac_plans WHERE goal_id=$G3 AND note='planner failed';")"
eq "and the node stays expandable" "1" "$(q "SELECT count(*) FROM lac_v_frontier WHERE goal_id=$G3;")"

suite "MALFORMED OUTPUT IS DROPPED, NOT FILED"

ok "a fourth goal" lac goal add "Messy planner" --criteria "x" --depth 2
G4="$(q "SELECT id FROM lac_goals WHERE title='Messy planner';")"
ok "plan with junk in the reply" lac goal plan "$G4" --planner "$W/messy"
# A planner that files garbage is worse than one that files nothing: garbage
# gets claimed, costs money and wastes a person.
eq "only the valid subtask was filed" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G4 AND parent_id IS NOT NULL;")"
eq "an out-of-range priority was clamped" "5" \
   "$(q "SELECT priority FROM lac_tasks WHERE goal_id=$G4 AND parent_id IS NOT NULL;")"
# Capability routing is what makes a subtask land on the right agent.
eq "requires flowed through to routing" "1" \
   "$(q "SELECT ('gpu' = ANY(requires))::int::text FROM lac_tasks
          WHERE goal_id=$G4 AND parent_id IS NOT NULL;")"

suite "BUDGET STOPS EXPANSION BEFORE IT SPENDS"

ok "a goal with a budget" lac goal add "Budgeted" --criteria "x" --depth 4 --budget 0.000001
G5="$(q "SELECT id FROM lac_goals WHERE title='Budgeted';")"
R5="$(q "SELECT root_task_id FROM lac_goals WHERE id=$G5;")"
eq "it may spend at first" "t" "$(q "SELECT lac_goal_may_spend($G5);")"
q "INSERT INTO lac_costs (task_id, agent, lane, cost_micros)
   VALUES ($R5, 'alice', 'research', 999999);" >/dev/null
eq "and not once it is over" "f" "$(q "SELECT lac_goal_may_spend($G5);")"
ok "planning stops" lac goal plan "$G5" --rounds 5 --planner "$W/splitter"
# The check is BEFORE expansion. A planner that discovers it is over budget by
# having already filed 400 tasks has not been stopped.
eq "and filed nothing" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G5 AND parent_id IS NOT NULL;")"

suite "THE CONTEXT PACK"

CTX="$(lac goal context "$R5")"
ok "it is valid JSON" bash -c "printf '%s' \"\$0\" | python3 -c 'import json,sys; json.load(sys.stdin)'" "$CTX"
contains "it carries the goal"      "Budgeted"      "$CTX"
contains "and the success criteria" "criteria"      "$CTX"
contains "and the archive it may reason about" "inventory" "$CTX"
contains "and what is left to spend" "budget_micros" "$CTX"
# Grounding is the whole point: a planner is shown a slice of what is REALLY
# held, which is what stops a model inventing sources it would like to exist.
contains "and the real gaps"        "timeline_gaps" "$CTX"

suite "FINDINGS COMPOUND"

ok "record a finding" lac goal finding "$G5" "The 1943 registers were destroyed in transit"
eq "it is stored" "1" "$(q "SELECT count(*) FROM lac_findings WHERE goal_id=$G5;")"
# Without this the fleet re-asks the same question forever.
contains "and the next planner will see it" "destroyed in transit" "$(lac goal context "$R5")"

suite "STATUS TELLS THE TRUTH"

ok "status renders" lac goal status "$GID"
eq "task count is right" "15" "$(q "SELECT tasks FROM lac_v_goal_status WHERE id=$GID;")"
eq "expansions are counted" "1" \
   "$(q "SELECT (expansions > 0)::int::text FROM lac_v_goal_status WHERE id=$GID;")"
# Progress over work that EXISTS, never over the objective. A progress bar that
# claims to know how close you are to "find the wreck" is a lie a budget holder
# would act on.
eq "progress is 0 with nothing done" "0" \
   "$(q "SELECT pct_of_known_work FROM lac_v_goal_status WHERE id=$GID;")"
q "UPDATE lac_tasks SET state='done' WHERE goal_id=$GID;" >/dev/null
eq "and 100 when all known work is done" "100" \
   "$(q "SELECT pct_of_known_work FROM lac_v_goal_status WHERE id=$GID;")"
contains "settling says what is left" "done" "$(q "SELECT lac_goal_settle($GID);")"

suite "ABANDONING STOPS THE WORK"

BEFORE="$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G4 AND state='open';")"
shell_ok "there was open work" "[ $BEFORE -gt 0 ]"
ok "abandon it" lac goal abandon "$G4"
eq "the goal is abandoned" "abandoned" "$(q "SELECT state FROM lac_goals WHERE id=$G4;")"
# Otherwise agents keep draining a tree nobody wants.
eq "and no work is left claimable" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G4 AND state IN ('open','blocked');")"

suite "THE OFFLINE PLANNER NEEDS NO MODEL"

printf 'PROVENANCE\n"Portrait of a Young Man" held by Jacques Goudstikker in Amsterdam on 4 May 1941.\n' > "$W/a.txt"
printf 'REGISTER\n"Portrait of a Young Man" moved to Munich on 3 July 1942. Hermann Goering named.\n' > "$W/b.txt"
printf 'SHIPMENT\n"Portrait of a Young Man" moved to Altaussee on 12 August 1944.\n' > "$W/c.txt"
ok "ingest a corpus" lac doc add "$W/a.txt" "$W/b.txt" "$W/c.txt" --source club
ok "extract"         lac doc extract
ok "build the web"   lac web build

ok "a research goal" lac goal add "Trace the painting" --criteria "chain of custody" --depth 2
G6="$(q "SELECT id FROM lac_goals WHERE title='Trace the painting';")"
ok "plan with no model at all" lac goal plan "$G6" --planner "$REPO/planners/offline"
eq "it produced work" "1" \
   "$(q "SELECT (count(*) > 0)::int::text FROM lac_tasks WHERE goal_id=$G6 AND parent_id IS NOT NULL;")"
# Grounded in the archive, not invented: 1943 is the year that is genuinely
# missing from this corpus.
contains "grounded in the real gap" "1943" \
   "$(q "SELECT string_agg(title, ' | ') FROM lac_tasks WHERE goal_id=$G6 AND parent_id IS NOT NULL;")"

suite "GOAL KIND"

# A brand new goal has no corpus for either planner to infer a shape from —
# --kind is the escape hatch for exactly that cold-start case.
ok "a software goal" lac goal add "GoldenEye 007 native tvOS port to 100%" \
     --criteria "boots on tvOS" --kind software
G7="$(q "SELECT id FROM lac_goals WHERE title='GoldenEye 007 native tvOS port to 100%';")"
eq "kind was stored"          "software" "$(q "SELECT kind FROM lac_goals WHERE id=$G7;")"
eq "the root task's lane follows kind, not a hardcoded default" \
   "software" "$(q "SELECT lane_tag FROM lac_tasks WHERE goal_id=$G7 AND parent_id IS NULL;")"
deny "an unknown kind is rejected" lac goal add "x" --criteria "y" --kind sql-injection

ok "plan the software goal offline" lac goal plan "$G7" --planner "$REPO/planners/offline"
contains "software gets a reproduce/fix shape, not a literature review" "Reproduce" \
   "$(q "SELECT string_agg(title, ' | ') FROM lac_tasks WHERE goal_id=$G7 AND parent_id IS NOT NULL;")"
eq "and none of it reads as a research task" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G7 AND parent_id IS NOT NULL AND title ILIKE 'Scope:%';")"
eq "subtasks inherit the goal's lane too" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G7 AND parent_id IS NOT NULL AND lane_tag <> 'software';")"

# --kind on plan corrects a goal created without one, and it sticks.
ok "an undeclared-kind goal" lac goal add "Migrate mail off the shared IP" --criteria "zero downtime"
G8="$(q "SELECT id FROM lac_goals WHERE title='Migrate mail off the shared IP';")"
eq "defaults to research" "research" "$(q "SELECT kind FROM lac_goals WHERE id=$G8;")"
ok "plan --kind corrects it in place" lac goal plan "$G8" --kind ops --planner "$REPO/planners/offline"
eq "the correction persisted" "ops" "$(q "SELECT kind FROM lac_goals WHERE id=$G8;")"
contains "ops gets a diagnose/execute shape" "Diagnose" \
   "$(q "SELECT string_agg(title, ' | ') FROM lac_tasks WHERE goal_id=$G8 AND parent_id IS NOT NULL;")"

suite "CONTRADICTIONS ARE A STATE, NOT A MESSAGE TO NOTICE"

ok "a goal to disagree about" lac goal add "Where does the relocation happen" --criteria "one clear duty"
G9="$(q "SELECT id FROM lac_goals WHERE title='Where does the relocation happen';")"
ok "one agent's finding" env LAC_NAME=alice lac goal finding "$G9" "sched.c owns it, three duties in one handler"
F1="$(q "SELECT id FROM lac_findings WHERE goal_id=$G9 AND by_whom='alice';")"
ok "a second agent's contradicting finding" \
   env LAC_NAME=bob lac goal finding "$G9" "the port never wired retrace at all" --contradicts "$F1"
F2="$(q "SELECT id FROM lac_findings WHERE goal_id=$G9 AND by_whom='bob';")"
eq "the contradiction is stored"      "$F1" "$(q "SELECT contradicts_id FROM lac_findings WHERE id=$F2;")"
eq "and shows up as unresolved"       "1"   "$(q "SELECT count(*) FROM lac_v_goal_contradictions WHERE goal_id=$G9;")"
contains "goal status surfaces it" "unresolved contradictions" "$(lac goal status "$G9" 2>&1)"
contains "and status names both findings" "$F2" "$(lac goal status "$G9" 2>&1)"

# A third agent settles it — both were partly right, but one is the record now.
ok "a third finding refutes neither, just adds detail" \
   env LAC_NAME=carol lac goal finding "$G9" "both: the handler had three duties, the port did none"
ok "bob's finding turns out to be the incomplete one" env LAC_NAME=carol lac goal refute "$F2" "only one of three duties named"
eq "confidence updated"               "refuted" "$(q "SELECT confidence FROM lac_findings WHERE id=$F2;")"
eq "the pair drops out on its own"    "0" "$(q "SELECT count(*) FROM lac_v_goal_contradictions WHERE goal_id=$G9;")"
NOSTATUS="$(lac goal status "$G9" 2>&1)"
not_contains "status stops flagging it" "unresolved contradictions" "$NOSTATUS"

deny "refuting an unknown finding fails" lac goal refute 999999
ok "corroborate is the other direction" env LAC_NAME=dana lac goal corroborate "$F1" "confirmed independently"
eq "confidence updated the other way" "corroborated" "$(q "SELECT confidence FROM lac_findings WHERE id=$F1;")"

CT="$(q "SELECT root_task_id FROM lac_goals WHERE id=$G9;")"
CTX="$(lac goal context "$CT" 2>&1)"
contains "the context pack carries contradicts_id to the planner" "contradicts_id" "$CTX"

suite "AND THE WORK IS ORDINARY WORK"

# The whole integration story: a planned subtask is a normal task, so every
# existing mechanism applies and nothing new had to be built.
T="$(q "SELECT id FROM lac_tasks WHERE goal_id=$G6 AND parent_id IS NOT NULL
         AND requires = '{}' ORDER BY id LIMIT 1;")"
ok "a planned task can be claimed" ctask claim "$T"
eq "and is owned"     "claimed" "$(q "SELECT state FROM lac_tasks WHERE id=$T;")"
eq "and still belongs to its goal" "$G6" "$(q "SELECT goal_id FROM lac_tasks WHERE id=$T;")"

report
