#!/usr/bin/env bash
# tests/locks.sh — a claim protects the files it touches.
#
# Claiming was already atomic, so two workers could not take the same TASK.
# Nothing stopped two workers taking two DIFFERENT tasks that both rewrite
# core/auth.py — the collision just moved from the queue to the file, where it
# is found later and more expensively.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_locks)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$REPO/identity:$PATH"
q() { psql "$DSN" -tAqc "$1"; }

suite "UNDECLARED TASKS BEHAVE EXACTLY AS BEFORE"

ok "file two tasks" bash -c "ctask add build 'first'  'no paths declared' 3 >/dev/null &&
                             ctask add build 'second' 'no paths declared' 3 >/dev/null"
T1="$(q "SELECT id FROM lac_tasks WHERE title='first';")"
T2="$(q "SELECT id FROM lac_tasks WHERE title='second';")"
# Opt-in per task: a queue that does not use paths must not change behaviour.
ok "claim one"        env LAC_NAME=alice ctask claim "$T1"
ok "and the other"    env LAC_NAME=bob   ctask claim "$T2"
eq "both are claimed" "2" "$(q "SELECT count(*) FROM lac_tasks WHERE state='claimed';")"
q "UPDATE lac_tasks SET state='done' WHERE id IN ($T1,$T2);" >/dev/null

suite "A DECLARED PATH IS EXCLUSIVE"

ok "two tasks that touch the same file" \
   bash -c "ctask add build 'refactor auth'  'rewrite the validator' 3 >/dev/null &&
            ctask add build 'add rate limit' 'also in auth'          3 >/dev/null"
A="$(q "SELECT id FROM lac_tasks WHERE title='refactor auth';")"
B="$(q "SELECT id FROM lac_tasks WHERE title='add rate limit';")"
ok "declare paths on both" bash -c "ctask paths $A core/auth.py >/dev/null &&
                                    ctask paths $B core/auth.py >/dev/null"
eq "the declaration is recorded" "write" "$(q "SELECT mode FROM lac_task_paths WHERE task_id=$A;")"

ok "alice takes the first"  env LAC_NAME=alice ctask claim "$A"
# The whole point. Bob's task is open, has no unmet deps and needs no
# capabilities — and is still not claimable.
eq "the second is genuinely open" "open" "$(q "SELECT state FROM lac_tasks WHERE id=$B;")"
eq "but not claimable"            "f"    "$(q "SELECT lac_claimable($B, 'bob');")"
deny "and bob is refused"         env LAC_NAME=bob ctask claim "$B"
eq "so it stayed open"            "open" "$(q "SELECT state FROM lac_tasks WHERE id=$B;")"

# "Claim failed" sends someone hunting for a race that never happened. Naming
# the holder tells them to go and talk to alice.
OUT="$(env LAC_NAME=bob ctask claim "$B" 2>&1 || true)"
contains "the refusal names the path"   "core/auth.py" "$OUT"
contains "and who holds it"             "alice"        "$OUT"
contains "and which task"               "#$A"          "$OUT"

suite "THE LOCK INHERITS THE LEASE"

# There must be no second thing that can leak. A path is held by a live claim
# and by nothing else, so releasing or reaping the task releases the path.
ok "give the task back" env LAC_NAME=alice ctask release "$A" "cannot finish"
eq "the path is free"        "0" "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='core/auth.py';")"
eq "and the second is claimable now" "t" "$(q "SELECT lac_claimable($B, 'bob');")"
ok "bob can take it"  env LAC_NAME=bob ctask claim "$B"
# You can only release your OWN claim — taking work off someone else is an
# admin action and should look like one.
deny "alice cannot release bobs claim" env LAC_NAME=alice ctask release "$B"

# A dead worker must not hold a file forever. The keeper releases the claim and
# the lock goes with it — same mechanism, not a parallel one.
q "UPDATE lac_tasks SET heartbeat_at = now() - interval '3 hours' WHERE id=$B;" >/dev/null
ok "the keeper reaps the stale claim" bash -c "LAC_NAME=keeper '$REPO/tasks/lac-keeper.sh' >/dev/null 2>&1"
eq "the claim was released" "open" "$(q "SELECT state FROM lac_tasks WHERE id=$B;")"
eq "and so was the path"    "0"    "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='core/auth.py';")"
q "UPDATE lac_tasks SET state='done' WHERE id IN ($A,$B);" >/dev/null

suite "READERS DO NOT BLOCK READERS"

# Without this a review task blocks every build task in the same directory, and
# people stop declaring paths at all.
ok "two review tasks" bash -c "ctask add review 'review auth' 'read only' 3 >/dev/null &&
                               ctask add review 'audit auth'  'read only' 3 >/dev/null"
R1="$(q "SELECT id FROM lac_tasks WHERE title='review auth';")"
R2="$(q "SELECT id FROM lac_tasks WHERE title='audit auth';")"
ok "declared read-only" bash -c "ctask paths $R1 --read core/auth.py >/dev/null &&
                                 ctask paths $R2 --read core/auth.py >/dev/null"
ok "first reader claims"  env LAC_NAME=alice ctask claim "$R1"
ok "second reader also claims" env LAC_NAME=bob ctask claim "$R2"
eq "both hold it"  "2" "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='core/auth.py';")"

# But a writer must wait for the readers.
ok "a writer wants it too" ctask add build 'rewrite auth' 'writes' 3
Wr="$(q "SELECT id FROM lac_tasks WHERE title='rewrite auth';")"
ok "declared write" bash -c "ctask paths $Wr core/auth.py >/dev/null"
eq "the writer is blocked by the readers" "f" "$(q "SELECT lac_claimable($Wr, 'carol');")"
q "UPDATE lac_tasks SET state='done' WHERE id IN ($R1,$R2);" >/dev/null
eq "and free once they finish"            "t" "$(q "SELECT lac_claimable($Wr, 'carol');")"

suite "OVERLAP, NOT IDENTITY"

# Tasks rarely touch exactly the same set. Any intersection is a conflict.
ok "two tasks with one path in common" \
   bash -c "ctask add build 'task X' 'auth + session' 3 >/dev/null &&
            ctask add build 'task Y' 'session + db'   3 >/dev/null"
X="$(q "SELECT id FROM lac_tasks WHERE title='task X';")"
Y="$(q "SELECT id FROM lac_tasks WHERE title='task Y';")"
ok "declare overlapping sets" bash -c "ctask paths $X core/auth.py core/session.py >/dev/null &&
                                       ctask paths $Y core/session.py core/db.py   >/dev/null"
ok "X claims"       env LAC_NAME=alice ctask claim "$X"
eq "Y is blocked on the shared path" "f" "$(q "SELECT lac_claimable($Y, 'bob');")"
eq "and the blocker is named"  "core/session.py" \
   "$(q "SELECT path FROM lac_path_conflicts($Y);")"
# A task touching none of the held paths is unaffected.
ok "an unrelated task" ctask add build 'task Z' 'docs only' 3
Z="$(q "SELECT id FROM lac_tasks WHERE title='task Z';")"
ok "declare a disjoint path" bash -c "ctask paths $Z docs/README.md >/dev/null"
eq "and it is claimable" "t" "$(q "SELECT lac_claimable($Z, 'bob');")"

suite "THE BOARD SAYS WHY"

# Open-but-unclaimable must be distinguishable from nobody-picked-it-up, or
# people conclude the queue is broken.
contains "blocked work is visible" "core/session.py" \
   "$(q "SELECT string_agg(path,',') FROM lac_v_blocked_by_path WHERE task_id=$Y;")"
contains "with who holds it" "alice" \
   "$(q "SELECT held_by FROM lac_v_blocked_by_path WHERE task_id=$Y LIMIT 1;")"
contains "holds lists the locks" "core/auth.py" "$(ctask holds)"

suite "STOPPING IN THE MIDDLE"

# A task has only ever had two outcomes: done, or not done. Real work stops in
# the middle constantly — three of five endpoints ported, the migration written
# but not the rollback. "Done" loses the remainder silently; "release" throws
# away what was achieved.
ok "a goal to hang it on" lac goal add "Port the API" --criteria "all endpoints" --depth 2
G="$(q "SELECT id FROM lac_goals WHERE title='Port the API';")"
q "INSERT INTO lac_tasks (title, detail, lane_tag, priority, raised_by, state, goal_id, requires)
   VALUES ('port endpoints','five of them','build',3,'alice','open',$G,'{python}');" >/dev/null
P="$(q "SELECT id FROM lac_tasks WHERE title='port endpoints';")"
ok "register a capable worker" cagent register dana --owner evan --caps python
ok "declare its paths"  bash -c "ctask paths $P api/v1.py api/v2.py >/dev/null"
ok "dana claims it"     env LAC_NAME=dana ctask claim "$P"

ok "dana reports three of five" \
   env LAC_NAME=dana ctask partial "$P" "ported /users /orders /items" --remaining "port /billing and /admin"

eq "the original is closed"        "done" "$(q "SELECT state FROM lac_tasks WHERE id=$P;")"
contains "with what was achieved" "ported /users" "$(q "SELECT result FROM lac_tasks WHERE id=$P;")"
contains "and marked partial"     "PARTIAL"       "$(q "SELECT result FROM lac_tasks WHERE id=$P;")"

R="$(q "SELECT id FROM lac_tasks WHERE title='port /billing and /admin';")"
shell_ok "a remainder task exists" "[ -n '$R' ]"
eq "it is open and claimable"   "open" "$(q "SELECT state FROM lac_tasks WHERE id=$R;")"
# The remainder must stay routable, or nobody qualified ever picks it up.
eq "it stayed on the goal"      "$G"   "$(q "SELECT goal_id FROM lac_tasks WHERE id=$R;")"
eq "kept the lane"              "build" "$(q "SELECT lane_tag FROM lac_tasks WHERE id=$R;")"
eq "kept the capability need"   "true" "$(q "SELECT ('python' = ANY(requires))::text FROM lac_tasks WHERE id=$R;")"
eq "and carried the paths over" "2"    "$(q "SELECT count(*) FROM lac_task_paths WHERE task_id=$R;")"
contains "and says what it continues" "Continues #$P" "$(q "SELECT detail FROM lac_tasks WHERE id=$R;")"

# The point of all of it: the roadmap must not count this goal as finished.
# The goal root plus the remainder — the point is simply that it is not zero.
eq "the goal still has open work" "1" \
   "$(q "SELECT (count(*) > 0)::int::text FROM lac_tasks WHERE goal_id=$G AND state='open';")"
not_contains "and is not 100% done" "100" \
   "$(q "SELECT pct_of_known_work::text FROM lac_v_goal_status WHERE id=$G;")"

# Freeing the claim frees the files — the remainder can be picked up by anyone.
eq "the paths were released"  "0" "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='api/v1.py';")"
deny "and only the claimant may report" env LAC_NAME=bob ctask partial "$R" "nope"

suite "THE WORKER AND THE DRAINER AGREE"

# The check lives in lac_claimable(), which ctask, the worker and the drainer
# all call — adding it to one caller would have created exactly the drift that
# function exists to prevent.
eq "one gate, not three" "1" \
   "$(q "SELECT (prosrc LIKE '%lac_paths_free%')::int::text
          FROM pg_proc WHERE proname='lac_claimable';")"
NEXT="$(env LAC_NAME=bob ctask next 2>/dev/null || true)"
not_contains "the queue does not offer blocked work" "task Y" "$NEXT"

suite "STANDALONE HOLDS: A PATH WITH NO OWNING TASK"

# Ongoing exclusive work, or a shared artefact two different tasks would both
# regenerate — neither fits "declare paths on a task", so a hold does not need
# one.
ok "bob holds a path" env LAC_NAME=bob ctask hold assets/bg.c --lane getv
eq "it shows up as held"        "1" "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='assets/bg.c';")"
eq "with no owning task"        ""  "$(q "SELECT task_id::text FROM lac_v_path_holders WHERE path='assets/bg.c';")"
deny "carol cannot also hold it" env LAC_NAME=carol ctask hold assets/bg.c --lane getv
OUT="$(env LAC_NAME=carol ctask hold assets/bg.c --lane getv 2>&1 || true)"
contains "the refusal names the holder" "bob" "$OUT"

ok "bob refreshes his own hold" env LAC_NAME=bob ctask hold assets/bg.c --lane getv --read
eq "still exactly one holder" "1" "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='assets/bg.c';")"
eq "mode updated in place"    "read" "$(q "SELECT mode FROM lac_path_claims WHERE path='assets/bg.c';")"

ok "bob heartbeats it" env LAC_NAME=bob ctask beat-path assets/bg.c
deny "carol cannot unhold bobs path" env LAC_NAME=carol ctask unhold assets/bg.c
ok "bob releases it" env LAC_NAME=bob ctask unhold assets/bg.c
eq "the path is free again" "0" "$(q "SELECT count(*) FROM lac_v_path_holders WHERE path='assets/bg.c';")"
deny "unholding it again fails" env LAC_NAME=bob ctask unhold assets/bg.c

suite "STANDALONE HOLDS CONFLICT WITH TASK CLAIMS, NOT JUST EACH OTHER"

# The whole point: a task's declared path and a standalone hold have to see
# each other through the one view, or this is two lock systems that happen to
# share a name.
ok "bob holds a path standalone" env LAC_NAME=bob ctask hold shared/gen.c --lane getv
ok "a task that also touches it" ctask add build 'regen shared table' 'writes shared/gen.c' 3
GT="$(q "SELECT id FROM lac_tasks WHERE title='regen shared table';")"
ok "declared" bash -c "ctask paths $GT shared/gen.c >/dev/null"
eq "the task is blocked by bobs hold" "f" "$(q "SELECT lac_claimable($GT, 'carol');")"
eq "and the conflict names it"        "shared/gen.c" "$(q "SELECT path FROM lac_path_conflicts($GT);")"
deny "carol cannot claim the task either" env LAC_NAME=carol ctask claim "$GT"

ok "bob releases the standalone hold" env LAC_NAME=bob ctask unhold shared/gen.c
eq "the task is claimable now" "t" "$(q "SELECT lac_claimable($GT, 'carol');")"
ok "carol claims it" env LAC_NAME=carol ctask claim "$GT"
# And the reverse: a live task claim on a path blocks a standalone hold on it.
deny "bob cannot standalone-hold carols live path" env LAC_NAME=bob ctask hold shared/gen.c --lane getv
q "UPDATE lac_tasks SET state='done' WHERE id=$GT;" >/dev/null

suite "A DEAD HOLDER'S PATH IS REAPED, NOT LEAKED"

ok "bob holds again" env LAC_NAME=bob ctask hold assets/hud.c --lane getv
q "UPDATE lac_path_claims SET heartbeat_at = now() - interval '3 hours' WHERE path='assets/hud.c';" >/dev/null
ok "the keeper reaps it" bash -c "LAC_NAME=keeper '$REPO/tasks/lac-keeper.sh' >/dev/null 2>&1"
eq "the hold is gone" "0" "$(q "SELECT count(*) FROM lac_path_claims WHERE path='assets/hud.c';")"

report
