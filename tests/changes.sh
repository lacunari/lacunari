#!/usr/bin/env bash
# tests/changes.sh — a unit of change: N files that land together or not at all.
#
# Strip the merge machinery off a git branch and the useful part remains: a
# changeset. `lac line set` moved ONE path, so a feature touching five files
# could half-land — five decisions where there should have been one.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_changes)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$REPO/identity:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }
cd "$W" || exit 1

mkdir -p src
printf 'def auth(u):\n    return u\n'     > src/auth.py
printf 'def session(s):\n    return s\n'  > src/session.py
printf 'ROUTES = []\n'                    > src/routes.py
ok "index a small tree" lac doc add src/auth.py src/session.py src/routes.py --source repo
ok "make a line"        lac line new main
V() { q "SELECT doc_hash FROM lac_contributions WHERE filename='$1' ORDER BY contributed_at DESC LIMIT 1;"; }

suite "ALL OR NOTHING"

# A feature touching three files is ONE decision.
printf 'def auth(u):\n    if not u: raise ValueError\n    return u\n' > src/auth.py
printf 'def session(s):\n    check(s)\n    return s\n'                > src/session.py
ok "new versions of two files" lac doc add src/auth.py src/session.py --source repo
A2="$(V src/auth.py)"; S2="$(V src/session.py)"

ok "open a change" lac change new "Harden auth" --line main
C="$(q "SELECT id FROM lac_changes WHERE title='Harden auth';")"
ok "stage both files" bash -c "lac change stage $C src/auth.py '$A2' >/dev/null &&
                               lac change stage $C src/session.py '$S2' >/dev/null"
eq "two files staged" "2" "$(q "SELECT files FROM lac_v_changes WHERE id=$C;")"
# Nothing has moved yet — staging is not landing.
eq "the line is untouched" "1" \
   "$(q "SELECT (doc_hash <> '$A2')::int::text FROM lac_line_docs
          WHERE line_id=(SELECT id FROM lac_lines WHERE name='main') AND path='src/auth.py';")"

eq "it is landable" "t" "$(q "SELECT lac_change_landable($C);")"
ok "land it"        lac change land "$C"
eq "both moved together" "2" \
   "$(q "SELECT count(*) FROM lac_line_docs
          WHERE line_id=(SELECT id FROM lac_lines WHERE name='main')
            AND doc_hash IN ('$A2','$S2');")"
eq "and the change is landed" "landed" "$(q "SELECT state FROM lac_changes WHERE id=$C;")"

suite "STAGING RECORDS AN ANCESTOR"

# base_hash is what the line held at staging time. Compare-and-swap and a real
# common ancestor out of one column — the thing this project did not have.
ok "another change" lac change new "Wire routes" --line main
C2="$(q "SELECT id FROM lac_changes WHERE title='Wire routes';")"
printf 'ROUTES = ["/login"]\n' > src/routes.py
ok "a new version" lac doc add src/routes.py --source repo
R2="$(V src/routes.py)"
BASE="$(q "SELECT doc_hash FROM lac_line_docs
            WHERE line_id=(SELECT id FROM lac_lines WHERE name='main') AND path='src/routes.py';")"
ok "stage it" bash -c "lac change stage $C2 src/routes.py '$R2' >/dev/null"
eq "the base was recorded" "$BASE" "$(q "SELECT base_hash FROM lac_change_paths WHERE change_id=$C2;")"
eq "and it reads as ready"  "ready" "$(q "SELECT status FROM lac_v_change_paths WHERE change_id=$C2;")"

suite "IF THE LINE MOVES, THE WHOLE CHANGE IS REFUSED"

# Somebody else lands on that path while this change is open.
printf 'ROUTES = ["/health"]\n' > src/routes.py
ok "someone else changes the same file" lac doc add src/routes.py --source repo
R3="$(V src/routes.py)"
ok "and lands it directly" bash -c "lac line set main src/routes.py '$R3' --force >/dev/null 2>&1 || lac line set main src/routes.py '$R3' >/dev/null 2>&1"

eq "the staged base has moved" "base_moved" \
   "$(q "SELECT status FROM lac_v_change_paths WHERE change_id=$C2;")"
eq "so it is not landable"     "f" "$(q "SELECT lac_change_landable($C2);")"
deny "and landing is refused"  lac change land "$C2"
# Refused, not half-applied. That is the entire point of a changeset.
eq "the line still holds theirs" "$R3" \
   "$(q "SELECT doc_hash FROM lac_line_docs
          WHERE line_id=(SELECT id FROM lac_lines WHERE name='main') AND path='src/routes.py';")"
OUT="$(lac change show "$C2" 2>&1)"
contains "and show says what moved" "base_moved" "$OUT"
contains "and how to look at it"    "lac doc diff" "$OUT"

# Re-staging against the new base is the whole recovery. No merge, because
# nothing was ever edited in parallel — the lock prevents that.
ok "re-stage against the new base" bash -c "lac change stage $C2 src/routes.py '$R2' >/dev/null"
eq "now landable"  "t" "$(q "SELECT lac_change_landable($C2);")"
ok "and it lands"  lac change land "$C2"

suite "A PARTIAL LAND IS IMPOSSIBLE"

# Three paths, one of them stale. Nothing may move.
printf 'def auth(u):\n    return u  # v3\n' > src/auth.py
ok "three new versions" bash -c "lac doc add src/auth.py --source repo >/dev/null"
A3="$(V src/auth.py)"
ok "a three-file change" lac change new "Refactor" --line main
C3="$(q "SELECT id FROM lac_changes WHERE title='Refactor';")"
ok "stage all three" bash -c "lac change stage $C3 src/auth.py '$A3' >/dev/null &&
                              lac change stage $C3 src/session.py '$S2' >/dev/null &&
                              lac change stage $C3 src/routes.py '$R2' >/dev/null"
BEFORE="$(q "SELECT string_agg(path || '=' || left(doc_hash,8), ',' ORDER BY path)
              FROM lac_line_docs WHERE line_id=(SELECT id FROM lac_lines WHERE name='main');")"
# Invalidate exactly one staged base.
q "UPDATE lac_change_paths SET base_hash = repeat('f',64)
    WHERE change_id=$C3 AND path='src/session.py';" >/dev/null
deny "landing is refused"       lac change land "$C3"
eq "and NOTHING moved" "$BEFORE" \
   "$(q "SELECT string_agg(path || '=' || left(doc_hash,8), ',' ORDER BY path)
          FROM lac_line_docs WHERE line_id=(SELECT id FROM lac_lines WHERE name='main');")"

suite "REVIEW BEFORE LAND"

ok "a change needing review" lac change new "Risky bit" --line main --review
C4="$(q "SELECT id FROM lac_changes WHERE title='Risky bit';")"
ok "stage something" bash -c "lac change stage $C4 src/auth.py '$A3' >/dev/null"
eq "not landable unapproved" "f" "$(q "SELECT lac_change_landable($C4);")"
deny "and refused"           lac change land "$C4"
ok "approve it"  env LAC_NAME=bob lac change approve "$C4"
eq "now landable" "t" "$(q "SELECT lac_change_landable($C4);")"

# An approval that predates the last edit is not an approval of what will land.
ok "edit after approval" bash -c "lac change stage $C4 src/session.py '$S2' >/dev/null"
eq "the approval was withdrawn" "" "$(q "SELECT COALESCE(approved_by,'') FROM lac_changes WHERE id=$C4;")"
eq "and it is not landable again" "f" "$(q "SELECT lac_change_landable($C4);")"
ok "re-approve"  env LAC_NAME=bob lac change approve "$C4"
ok "then it lands" lac change land "$C4"

suite "GUARDS"

ok "an empty change" lac change new "Nothing here" --line main
C5="$(q "SELECT id FROM lac_changes WHERE title='Nothing here';")"
deny "cannot land nothing" lac change land "$C5"
ok "abandon it" lac change abandon "$C5"
eq "abandoned"  "abandoned" "$(q "SELECT state FROM lac_changes WHERE id=$C5;")"
deny "and cannot be landed after" lac change land "$C5"

ok "a frozen line refuses changes too" lac line freeze main
ok "a change against it" lac change new "Against frozen" --line main
C6="$(q "SELECT id FROM lac_changes WHERE title='Against frozen';")"
ok "stage" bash -c "lac change stage $C6 src/auth.py '$A3' >/dev/null"
eq "not landable while frozen" "f" "$(q "SELECT lac_change_landable($C6);")"
deny "and refused"             lac change land "$C6"
ok "thaw"  lac line thaw main
eq "landable again" "t" "$(q "SELECT lac_change_landable($C6);")"

deny "a change needs a real line" lac change new "Nowhere" --line no-such-line

suite "A CHANGESET CANNOT BYPASS A CLAIM"

# 016 made a claim protect the files a task touches. 018 wrote to those same
# paths and never consulted the locks — so the guarantee could be walked around
# by claiming nothing and landing a changeset instead. A lock that only stops
# the honest path is the worst kind: one that makes people believe they are safe.
ok "someone claims a file"  ctask add build 'holding auth' 'mine' 3
HT="$(q "SELECT id FROM lac_tasks WHERE title='holding auth';")"
ok "declaring the path" bash -c "ctask paths $HT src/auth.py >/dev/null"
ok "and claiming it"    env LAC_NAME=dana ctask claim "$HT"

ok "an unrelated change to that file" lac change new "Sneak in" --line main
CS="$(q "SELECT id FROM lac_changes WHERE title='Sneak in';")"
ok "stage it" bash -c "lac change stage $CS src/auth.py '$A3' >/dev/null"
eq "the foreign lock is seen"  "1" "$(q "SELECT locked FROM lac_v_changes WHERE id=$CS;")"
eq "so it is not landable"     "f" "$(q "SELECT lac_change_landable($CS);")"
OUT="$(lac change land "$CS" 2>&1 || true)"
deny "and landing is refused"  lac change land "$CS"
# Naming the holder, because "cannot land" sends someone reading SQL.
contains "the refusal names the path"   "src/auth.py" "$OUT"
contains "and who is holding it"        "dana"        "$OUT"
contains "and shows it in show"         "held by someone else" "$(lac change show "$CS" 2>&1)"

# The exception that must exist: a change FOR that task may land on its paths.
# Without it the correct workflow would be the one thing forbidden.
ok "a change attached to the holding task" lac change new "Legit" --line main --task "$HT"
CL="$(q "SELECT id FROM lac_changes WHERE title='Legit';")"
ok "stage the same path" bash -c "lac change stage $CL src/auth.py '$A3' >/dev/null"
eq "its own lock does not block it" "0" "$(q "SELECT locked FROM lac_v_changes WHERE id=$CL;")"
eq "and it is landable"             "t" "$(q "SELECT lac_change_landable($CL);")"
ok "and it lands"  lac change land "$CL"

# Releasing the claim unblocks the other one, same as everywhere else.
ok "release the claim" env LAC_NAME=dana ctask release "$HT"
eq "now the outsider can land" "t" "$(q "SELECT lac_change_landable($CS);")"

suite "ASSEMBLED FROM A TASK"

# The task already declared what it will touch and the claim locked it, so the
# changeset can be built from that rather than retyped.
ok "a task with paths" ctask add build 'do the thing' 'detail' 3
T="$(q "SELECT id FROM lac_tasks WHERE title='do the thing';")"
ok "declare them" bash -c "ctask paths $T src/auth.py src/session.py >/dev/null"
ok "a change for it" lac change new "From the task" --line main --task "$T"
C7="$(q "SELECT id FROM lac_changes WHERE title='From the task';")"
ok "stage from the task" bash -c "lac change stage $C7 --from-task $T >/dev/null"
eq "both declared paths staged" "2" "$(q "SELECT files FROM lac_v_changes WHERE id=$C7;")"
eq "and the change knows its task" "$T" "$(q "SELECT task_id FROM lac_changes WHERE id=$C7;")"
# Staged at the CURRENT version, so it is a no-op until pointed at new ones —
# which is the honest starting state, not a pretend change.
eq "staged as no-ops until repointed" "2" \
   "$(q "SELECT count(*) FROM lac_v_change_paths WHERE change_id=$C7 AND status='no_change';")"

report
