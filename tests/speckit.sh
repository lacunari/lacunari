#!/usr/bin/env bash
# tests/speckit.sh — running a GitHub Spec Kit plan as an real fleet.
#
# Spec Kit turns a spec into tasks.md and stops. That file is the front half of
# this pipeline; these assertions are about the trip into the back half.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_speckit)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="evan"
export PATH="$REPO/bin:$REPO/tasks:$REPO/identity:$PATH"
psql "$DSN" -q -f "$REPO/schema/views.sql" >/dev/null 2>&1
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }
x() { q "SELECT $1 FROM lac_tasks WHERE external_id='$2';"; }

cat > "$W/tasks.md" <<'EOF'
# Tasks: User Authentication

## Phase 1: Setup
- [x] T001 Create project structure per implementation plan
- [ ] T002 [P] Configure linting in pyproject.toml

## Phase 2: Foundational (blocking prerequisites)
- [ ] T003 Set up database schema in src/db/schema.sql
- [ ] T004 [P] Add config loader in src/config.py

## Phase 3: User Story 1 - Registration (P1)
- [ ] T005 [P] [US1] Create User model in src/models/user.py
- [ ] T006 [US1] Implement UserService in src/services/user_service.py
- [ ] T007 [US1] Wire the registration route in src/api/routes.py

## Phase 4: Polish
- [ ] T008 [P] Update the README.md
EOF

suite "IMPORTING A PLAN"

ok "import tasks.md" "$REPO/connectors/spec-kit" "$W/tasks.md"
eq "every task arrived"     "8" "$(q "SELECT count(*) FROM lac_tasks WHERE source='spec-kit';")"
# Spec Kit's own ids are the upstream key, so re-running is a sync not a copy.
ok "re-import is idempotent" "$REPO/connectors/spec-kit" "$W/tasks.md"
eq "and nothing duplicated" "8" "$(q "SELECT count(*) FROM lac_tasks WHERE source='spec-kit';")"

suite "WHAT SURVIVES THE TRIP"

eq "a checked task arrives done"  "done" "$(x state T001)"
eq "an unchecked task is open"    "open" "$(x state T002)"
# The user story becomes the lane so one story's work stays together.
eq "the user story became a lane" "us1"  "$(x lane_tag T005)"
eq "and a phase-only task did not" "build" "$(x lane_tag T003)"
eq "earlier phases are more urgent" "1"  "$(x priority T001)"
eq "later phases less so"           "4"  "$(x priority T008)"

suite "[P] MEANS NO BLOCKING DEPENDENCIES"

# Spec Kit defines [P] as "parallelisable: different files, no blocking
# dependencies". A [P] task must therefore not inherit its neighbour's ordering.
# The outer table must be aliased: unqualified `depends_on` inside the subquery
# binds to the INNER table, which silently compares a row to itself.
eq "a sequential task waits for the one before it" "T005" \
   "$(q "SELECT p.external_id FROM lac_tasks t
           JOIN lac_tasks p ON p.id = t.depends_on[1]
          WHERE t.external_id='T006';")"
eq "and the next one waits for that"               "T006" \
   "$(q "SELECT p.external_id FROM lac_tasks t
           JOIN lac_tasks p ON p.id = t.depends_on[1]
          WHERE t.external_id='T007';")"
# A [P] task must not inherit its neighbour's ordering.
eq "a parallel task waits on the gate, not its neighbour" "T004" \
   "$(q "SELECT p.external_id FROM lac_tasks t
           JOIN lac_tasks p ON p.id = t.depends_on[1]
          WHERE t.external_id='T005';")"

suite "FOUNDATIONAL MEANS BLOCKING"

# Phase 2 is named "Foundational (blocking prerequisites)". Importing that as
# ordinary sequencing would let a [P] task in a later phase start immediately,
# which is the opposite of what it says.
eq "setup work is claimable now"     "t" "$(q "SELECT lac_claimable((SELECT id FROM lac_tasks WHERE external_id='T002'),'dana');")"
eq "foundational work is claimable"  "t" "$(q "SELECT lac_claimable((SELECT id FROM lac_tasks WHERE external_id='T003'),'dana');")"
eq "but story work is not, yet"      "f" "$(q "SELECT lac_claimable((SELECT id FROM lac_tasks WHERE external_id='T005'),'dana');")"
eq "nor is a [P] task in a later phase" "f" "$(q "SELECT lac_claimable((SELECT id FROM lac_tasks WHERE external_id='T008'),'dana');")"

# Finish the foundation and the plan opens up on its own.
q "UPDATE lac_tasks SET state='done' WHERE external_id IN ('T003','T004');" >/dev/null
eq "finishing it releases the stories" "t" \
   "$(q "SELECT lac_claimable((SELECT id FROM lac_tasks WHERE external_id='T005'),'dana');")"

suite "THE FILE PATHS ARE THE POINT"

# Spec Kit writes an explicit path into most tasks, which is exactly the
# declaration ctask paths needs — so path locking works across two tools that
# were not designed with each other in mind.
eq "paths were declared" "5" "$(q "SELECT count(*) FROM lac_task_paths;")"
eq "on the right task"   "src/models/user.py" \
   "$(q "SELECT tp.path FROM lac_task_paths tp JOIN lac_tasks t ON t.id=tp.task_id
          WHERE t.external_id='T005';")"
# Conservative extraction: a wrong path locks a file nobody is touching, which
# is worse than declaring none.
eq "no path invented for a task without one" "0" \
   "$(q "SELECT count(*) FROM lac_task_paths tp JOIN lac_tasks t ON t.id=tp.task_id
          WHERE t.external_id='T001';")"

# And the lock actually bites.
T5="$(x id T005)"; T6="$(x id T006)"
q "UPDATE lac_tasks SET depends_on='{}' WHERE external_id IN ('T005','T006');" >/dev/null
q "INSERT INTO lac_task_paths(task_id,path) VALUES ($T6,'src/models/user.py')
   ON CONFLICT DO NOTHING;" >/dev/null
ok "one agent takes T005"  env LAC_NAME=alice ctask claim "$T5"
eq "and the other cannot take T006" "f" "$(q "SELECT lac_claimable($T6,'bob');")"
q "UPDATE lac_tasks SET state='open', owner=NULL WHERE id=$T5;" >/dev/null
q "DELETE FROM lac_task_paths WHERE task_id=$T6 AND path='src/models/user.py';" >/dev/null

suite "A PLAN THAT IS NOT ONE"

printf '# Notes\n\nJust some prose, no tasks here.\n' > "$W/not-tasks.md"
deny "a file with no tasks is refused" "$REPO/connectors/spec-kit" "$W/not-tasks.md"

report
