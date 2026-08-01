#!/usr/bin/env bash
# tests/scale.sh — hierarchy, and the claim path under load.
#
# The numbers here are the reason 003_scale.sql exists. Before it, claiming one
# task out of 50,000 gated ones filtered 5,555 rows and touched 49,562 buffers
# (~66ms); the department roll-up never returned at all.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_scale)" || { echo "✗ could not create the test database" >&2; exit 1; }
psql "$DSN" -q -f "$REPO/schema/views.sql" >/dev/null 2>&1 || true
export LAC_DSN="$DSN" LAC_NAME="w1"
export PATH="$REPO/bin:$REPO/tasks:$REPO/identity:$PATH"
q() { psql "$DSN" -tAqc "$1"; }

suite "HIERARCHY"
q "DELETE FROM lac_tasks; ALTER SEQUENCE lac_tasks_id_seq RESTART WITH 1;" >/dev/null
ctask add product "Programme" "" 1 >/dev/null
ok "add a child"        ctask sub 1 backend "Subsystem A" "" 1
ok "add a grandchild"   ctask sub 2 backend "Leaf task" "" 1
eq "tree_path records ancestry" "{1,2}" "$(q "SELECT tree_path FROM lac_tasks WHERE id=3;")"
eq "root has an empty path"     "{}"    "$(q "SELECT tree_path FROM lac_tasks WHERE id=1;")"
deny "a task cannot parent itself" psql "$DSN" -qc "UPDATE lac_tasks SET parent_id=3 WHERE id=3;"
deny "cycles are refused"          psql "$DSN" -qc "UPDATE lac_tasks SET parent_id=3 WHERE id=1;"
deny "an unknown parent is refused" psql "$DSN" -qc "UPDATE lac_tasks SET parent_id=99999 WHERE id=3;"
# Re-parenting must carry the subtree with it.
ctask add product "Other programme" "" 1 >/dev/null
psql "$DSN" -qc "UPDATE lac_tasks SET parent_id=4 WHERE id=2;" >/dev/null
eq "re-parenting moves descendants too" "{4,2}" "$(q "SELECT tree_path FROM lac_tasks WHERE id=3;")"
contains "tree view renders the subtree" "Leaf task" "$(ctask tree 4)"
eq "rollup counts the subtree" "2" "$(q "SELECT descendants FROM lac_v_tree WHERE id=4;")"
psql "$DSN" -qc "UPDATE lac_tasks SET state='done' WHERE id=3;" >/dev/null
eq "rollup tracks progress" "50.0" "$(q "SELECT pct_done FROM lac_v_tree WHERE id=4;")"

suite "DEPS_UNMET COUNTER"
q "DELETE FROM lac_tasks; ALTER SEQUENCE lac_tasks_id_seq RESTART WITH 1;" >/dev/null
ctask add x "a" "" 1 >/dev/null; ctask add x "b" "" 1 >/dev/null; ctask add x "c" "" 1 >/dev/null
ctask dep 3 needs 1,2 >/dev/null
eq "counts both dependencies"     "2" "$(q "SELECT deps_unmet FROM lac_tasks WHERE id=3;")"
psql "$DSN" -qc "UPDATE lac_tasks SET state='done' WHERE id=1;" >/dev/null
eq "decrements when one finishes" "1" "$(q "SELECT deps_unmet FROM lac_tasks WHERE id=3;")"
psql "$DSN" -qc "UPDATE lac_tasks SET state='done' WHERE id=2;" >/dev/null
eq "reaches zero"                 "0" "$(q "SELECT deps_unmet FROM lac_tasks WHERE id=3;")"
psql "$DSN" -qc "UPDATE lac_tasks SET state='open' WHERE id=1;" >/dev/null
eq "re-gates when one reopens"    "1" "$(q "SELECT deps_unmet FROM lac_tasks WHERE id=3;")"
eq "counter agrees with the truth" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE deps_unmet <> lac_count_unmet(depends_on);")"

suite "SCALE — 20,000 tasks"
q "DELETE FROM lac_tasks; ALTER SEQUENCE lac_tasks_id_seq RESTART WITH 1;" >/dev/null
psql "$DSN" -q <<'SQL' >/dev/null
INSERT INTO lac_tasks(title, lane_tag, priority, raised_by)
SELECT 'dept ' || d, 'product', 1, 'seed' FROM generate_series(1,5) d;
INSERT INTO lac_tasks(title, detail, lane_tag, priority, raised_by, parent_id)
SELECT 'task ' || d || '-' || t, 'echo x', 'work', 1 + (t % 9), 'seed', d
  FROM generate_series(1,5) d, generate_series(1,4000) t;
UPDATE lac_tasks c SET depends_on = ARRAY[c.id - 1]
 WHERE c.parent_id IS NOT NULL AND c.id > 6
   AND EXISTS (SELECT 1 FROM lac_tasks p WHERE p.id = c.id-1 AND p.parent_id = c.parent_id);
ANALYZE lac_tasks;
SQL
eq "20,005 tasks present" "20005" "$(q "SELECT count(*) FROM lac_tasks;")"
eq "the counter is consistent across all of them" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE deps_unmet <> lac_count_unmet(depends_on);")"

# The claim must not degrade with queue depth. The ready-index means it reads a
# handful of pages regardless of how many gated tasks are queued ahead.
START="$(date +%s%N)"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  q "SELECT id FROM lac_tasks WHERE state='open' AND lane_tag='work' AND deps_unmet=0 ORDER BY priority, created_at LIMIT 1;" >/dev/null
done
MS=$(( ( $(date +%s%N) - START ) / 10000000 ))
shell_ok "10 claims stay fast (${MS}0ms total)" "[ $MS -lt 200 ]"

BUFFERS="$(q "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
              SELECT id FROM lac_tasks WHERE state='open' AND lane_tag='work' AND deps_unmet=0
              ORDER BY priority, created_at LIMIT 1;" | python3 -c "
import json,sys
p = json.loads(sys.stdin.read())[0]['Plan']
print(p.get('Shared Hit Blocks',0) + p.get('Shared Read Blocks',0))" 2>/dev/null || echo 999999)"
shell_ok "a claim touches few pages ($BUFFERS)" "[ ${BUFFERS:-999999} -lt 2000 ]"

# The roll-up must return. It previously did not.
START="$(date +%s%N)"
ROWS="$(q "SELECT count(*) FROM lac_v_tree WHERE depth IS NULL;")"
MS=$(( ( $(date +%s%N) - START ) / 1000000 ))
eq "five departments roll up" "5" "$ROWS"
shell_ok "the roll-up returns quickly (${MS}ms)" "[ $MS -lt 5000 ]"

suite "SUBTREE BUDGETS"
ok "a budget can name a subtree" lac spend budget tree:1 5.00
deny "a budget cannot name a task that does not exist" lac spend budget tree:999999 5.00
CHILD="$(q "SELECT id FROM lac_tasks WHERE parent_id=1 LIMIT 1;")"
q "INSERT INTO lac_costs(task_id,agent,lane,cost_micros) VALUES ($CHILD,'w1','work',6000000);" >/dev/null
eq "a child's spend counts against the subtree" "1" \
   "$(q "SELECT (lac_spent_today('tree:1') >= 6000000)::int;")"
eq "and the budget reads as blocked for that task" "t" \
   "$(q "SELECT lac_task_budget_blocked($CHILD,'w1');")"
OTHER="$(q "SELECT id FROM lac_tasks WHERE parent_id=2 LIMIT 1;")"
eq "a sibling department is unaffected" "f" \
   "$(q "SELECT lac_task_budget_blocked($OTHER,'w1');")"
ok "remove it" lac spend budget tree:1 off

report
