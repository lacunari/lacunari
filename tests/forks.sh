#!/usr/bin/env bash
# tests/forks.sh — a second attempt at the same objective.
#
# "Let me try this without committing to it" is why people reach for a git
# branch. Branching the CONTENT would mean adopting merge-conflict semantics
# and losing the property that makes merges here unable to conflict. The need
# was never really about the files — it is about the PLAN.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_forks)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$REPO/identity:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

# A planner that always splits in two, so the shape is observable without
# depending on what a real planner finds.
cat > "$W/split" <<'EOF'
#!/usr/bin/env bash
cat > /dev/null
echo '{"atomic":false,"subtasks":[{"title":"left","priority":3},{"title":"right","priority":3}]}'
EOF
chmod +x "$W/split"

suite "AN ORIGINAL ATTEMPT"

ok "a goal" lac goal add "Make the importer fast" \
   --criteria "under 30s for 10k rows" --criteria "no data loss" --depth 3 --budget 10.00
G="$(q "SELECT id FROM lac_goals WHERE title='Make the importer fast';")"
ok "plan it"      lac goal plan "$G" --planner "$W/split"
ok "learn something" lac goal finding "$G" "The bottleneck is one INSERT per row"
ok "and something else" lac goal finding "$G" "COPY is 40x faster in a spike"
eq "it has work"     "1" "$(q "SELECT (count(*) > 1)::int::text FROM lac_tasks WHERE goal_id=$G;")"
eq "and findings"    "2" "$(q "SELECT count(*) FROM lac_findings WHERE goal_id=$G;")"

suite "FORKING THE PLAN, NOT THE FILES"

ok "fork it" lac goal fork "$G" "Make the importer fast — streaming approach" \
   --approach "stream instead of batching"
F="$(q "SELECT id FROM lac_goals WHERE title LIKE '%streaming approach';")"
shell_ok "the fork exists" "[ -n '$F' ]"
eq "and records its parent" "$G" "$(q "SELECT forked_from FROM lac_goals WHERE id=$F;")"

# Same objective means the same bar. A fork that could quietly relax the
# criteria would win every comparison by moving the goalposts.
eq "criteria carried over"  "2"    "$(q "SELECT cardinality(criteria) FROM lac_goals WHERE id=$F;")"
eq "and the budget"         "$(q "SELECT budget_micros FROM lac_goals WHERE id=$G;")" \
                                   "$(q "SELECT budget_micros FROM lac_goals WHERE id=$F;")"
eq "and the depth cap"      "$(q "SELECT max_depth FROM lac_goals WHERE id=$G;")" \
                                   "$(q "SELECT max_depth FROM lac_goals WHERE id=$F;")"
eq "it got a root task"     "1"    "$(q "SELECT (root_task_id IS NOT NULL)::int::text FROM lac_goals WHERE id=$F;")"
contains "which says where it came from" "Forked from goal #$G" \
   "$(q "SELECT detail FROM lac_tasks WHERE goal_id=$F AND parent_id IS NULL;")"

suite "KNOWLEDGE FLOWS DOWN, WORK DOES NOT"

# The whole design decision. Copying the tasks would just be two teams doing the
# same work; copying nothing would make the fork re-ask what the parent already
# answered.
eq "no tasks were inherited" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$F;")"
eq "but every finding is visible" "2" \
   "$(q "SELECT count(*) FROM lac_v_goal_knowledge WHERE goal_id=$F;")"
eq "and marked as inherited"      "2" \
   "$(q "SELECT count(*) FROM lac_v_goal_knowledge WHERE goal_id=$F AND inherited;")"
eq "the original sees only its own" "0" \
   "$(q "SELECT count(*) FROM lac_v_goal_knowledge WHERE goal_id=$G AND inherited;")"

# A planner working the fork must actually be shown them, or the inheritance is
# a database fact with no effect on anything.
RT="$(q "SELECT root_task_id FROM lac_goals WHERE id=$F;")"
CTX="$(lac goal context "$RT")"
contains "the context pack carries them" "COPY is 40x faster" "$CTX"
contains "and flags them as inherited"   "inherited"          "$CTX"

suite "THE FORK IS A REAL GOAL"

ok "it can be planned"  lac goal plan "$F" --planner "$W/split"
eq "and grew its own tree" "1" \
   "$(q "SELECT (count(*) > 1)::int::text FROM lac_tasks WHERE goal_id=$F;")"
# Two attempts, two independent trees.
eq "without touching the original" "3" "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$G;")"
ok "findings can be recorded against it" lac goal finding "$F" "Streaming needs a bounded buffer"
eq "its own findings are not inherited" "1" \
   "$(q "SELECT count(*) FROM lac_v_goal_knowledge WHERE goal_id=$F AND NOT inherited;")"

suite "COMPARING ATTEMPTS"

OUT="$(lac goal compare "$G")"
contains "the original appears" "(original)"        "$OUT"
contains "and the fork"         "stream instead"    "$OUT"
# Comparing from either side must show the same family, or you get a different
# answer depending on which one you happened to ask about.
eq "both sides see two attempts" "2" \
   "$(q "SELECT count(*) FROM lac_v_goal_attempts WHERE original=$G;")"
eq "and asking the fork agrees"  "2" \
   "$(q "SELECT count(*) FROM lac_v_goal_attempts
          WHERE original = (SELECT COALESCE(forked_from,id) FROM lac_goals WHERE id=$F);")"
# Measurements, never a verdict — "better" depends on criteria no query weighs.
contains "it refuses to pick a winner" "not a verdict" "$OUT"

suite "ABANDONING THE LOSER IS CHEAP"

ok "abandon the fork" lac goal abandon "$F"
eq "it is abandoned"  "abandoned" "$(q "SELECT state FROM lac_goals WHERE id=$F;")"
# Otherwise agents keep draining a tree nobody wants.
eq "and its work is off the board" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE goal_id=$F AND state IN ('open','blocked');")"
# Planning moves a goal to 'running', so the assertion is that abandoning the
# fork did not touch the original — not that it is still in its initial state.
eq "the original is not abandoned"  "false" \
   "$(q "SELECT (state = 'abandoned')::text FROM lac_goals WHERE id=$G;")"
eq "and still has its work"        "1" \
   "$(q "SELECT (count(*) > 0)::int::text FROM lac_tasks WHERE goal_id=$G AND state='open';")"
# The record survives — you should be able to say why the abandoned approach
# was abandoned.
eq "the attempt is still comparable" "2" "$(q "SELECT count(*) FROM lac_v_goal_attempts WHERE original=$G;")"

suite "LINEAGE TERMINATES"

# A hand-edited row must not be able to hang every query that touches the goal.
q "UPDATE lac_goals SET forked_from = $F WHERE id = $G;" >/dev/null
ok "a fork cycle does not hang" bash -c "psql '$DSN' -tAqc 'SELECT count(*) FROM lac_goal_lineage($G)' >/dev/null"

report
