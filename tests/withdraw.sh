#!/usr/bin/env bash
# tests/withdraw.sh — a suggestion that stops being true must leave the board.
#
# This exists because of a real incident: the research planner was fixed so it
# stopped proposing "Corroborate X from a second source" against a codebase, and
# six such tasks stayed on the live board because correcting a generator does not
# retract what it has already emitted. They had to be withdrawn by hand.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_withdraw)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

suite "SUGGESTIONS CARRY AN IDENTITY"

# Two files deliberately share a title. Deduping on the title alone would let
# one file's suggestion suppress the other's.
mkdir -p "$W/a" "$W/b"
printf 'def alpha_one(x):\n    return x\n' > "$W/a/mod.py"
printf 'def beta_two(y):\n    return y\n'  > "$W/b/mod.py"
ok "catalogue two files with the same name" lac doc add "$W/a/mod.py" "$W/b/mod.py" --source repo
ok "extract" lac doc extract

eq "every suggestion has a key" "0" \
   "$(q "SELECT count(*) FROM lac_v_all_suggestions WHERE key IS NULL OR key='';")"
eq "keys are unique"            "0" \
   "$(q "SELECT count(*) FROM (SELECT key FROM lac_v_all_suggestions
          GROUP BY key HAVING count(*) > 1) z;")"

suite "DISPATCH RECORDS WHERE A TASK CAME FROM"

ok "dispatch" lac web suggest --dispatch --limit 30
eq "tasks carry their suggestion key" "0" \
   "$(q "SELECT count(*) FROM lac_tasks
          WHERE raised_by='alice' AND suggestion_key IS NULL;")"
# Same-titled files must both be represented — the bug that title-dedup caused.
eq "both same-named files were filed" "2" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE title = 'Document mod.py';")"

BEFORE="$(q "SELECT count(*) FROM lac_tasks;")"
ok "dispatch again" lac web suggest --dispatch --limit 30
eq "nothing was duplicated" "$BEFORE" "$(q "SELECT count(*) FROM lac_tasks;")"

suite "REPAIR WITHDRAWS THE WORK"

# Pick a real undocumented-file suggestion and satisfy it, the way a person
# would: by writing the documentation.
K="$(q "SELECT suggestion_key FROM lac_tasks
         WHERE suggestion_key LIKE 'undocumented:%' AND state='open' ORDER BY id LIMIT 1;")"
T="$(q "SELECT id FROM lac_tasks WHERE suggestion_key = '$K';")"
shell_ok "there is an undocumented file on the board" "[ -n '$K' ]"
eq "and its suggestion currently holds" "t" \
   "$(q "SELECT still_suggested FROM lac_v_suggested_work WHERE id = $T;")"

printf '# Notes\n\nmod.py holds the alpha_one and beta_two helpers.\n' > "$W/notes.md"
ok "document it"  lac doc add "$W/notes.md" --source repo
ok "extract"      lac doc extract
eq "the suggestion no longer holds" "f" \
   "$(q "SELECT still_suggested FROM lac_v_suggested_work WHERE id = $T;")"
# It is still on the board until something withdraws it — that is the bug.
eq "but the task is still open" "open" "$(q "SELECT state FROM lac_tasks WHERE id = $T;")"

N="$(q "SELECT lac_withdraw_suggestions('alice');")"
shell_ok "withdrawal closes something" "[ ${N:-0} -ge 1 ]"
eq "the repaired task is closed"   "done" "$(q "SELECT state FROM lac_tasks WHERE id = $T;")"
# Marked, never deleted: the board should be able to say why work vanished.
contains "and says why" "withdrawn" "$(q "SELECT result FROM lac_tasks WHERE id = $T;")"

suite "WITHDRAWAL IS NARROW ON PURPOSE"

# Work somebody has claimed is theirs. A queue that yanks a task out from under
# a worker because a view changed is worse than a stale row.
K2="$(q "SELECT suggestion_key FROM lac_tasks
          WHERE state='open' AND suggestion_key IS NOT NULL ORDER BY id LIMIT 1;")"
T2="$(q "SELECT id FROM lac_tasks WHERE suggestion_key = '$K2';")"
ok "claim one" ctask claim "$T2"
q "UPDATE lac_tasks SET suggestion_key = 'undocumented:vanished' WHERE id = $T2;" >/dev/null
eq "its suggestion is gone" "f" \
   "$(q "SELECT still_suggested FROM lac_v_suggested_work WHERE id = $T2;")"
q "SELECT lac_withdraw_suggestions('alice');" >/dev/null
eq "a claimed task is NOT withdrawn" "claimed" "$(q "SELECT state FROM lac_tasks WHERE id = $T2;")"

# A task a human filed has no suggestion_key and must never be touched.
ctask add general "a human wrote this" "by hand" 3 >/dev/null 2>&1
eq "human tasks have no key" "1" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE title='a human wrote this' AND suggestion_key IS NULL;")"
q "SELECT lac_withdraw_suggestions('alice');" >/dev/null
eq "and are never withdrawn" "open" \
   "$(q "SELECT state FROM lac_tasks WHERE title='a human wrote this';")"

suite "AND DISPATCH DOES IT FOR YOU"

# The nightly run has to withdraw as well as emit, or the board grows for ever
# and the done and the outstanding look identical.
printf 'def gamma_three(z):\n    return z\n' > "$W/a/extra.py"
ok "add a file" lac doc add "$W/a/extra.py" --source repo
ok "extract"    lac doc extract
ok "dispatch"   lac web suggest --dispatch --limit 30
E="$(q "SELECT id FROM lac_tasks WHERE suggestion_key LIKE 'undocumented:%'
         AND title LIKE '%extra.py%' AND state='open' LIMIT 1;")"
shell_ok "the new file was proposed" "[ -n '$E' ]"

printf '# More\n\nextra.py holds gamma_three.\n' > "$W/more.md"
ok "document it"          lac doc add "$W/more.md" --source repo
ok "extract"              lac doc extract
OUT="$(lac web suggest --dispatch --limit 30 2>&1)"
contains "dispatch reports the withdrawal" "withdrew" "$OUT"
eq "and the repaired task is closed" "done" "$(q "SELECT state FROM lac_tasks WHERE id = $E;")"

report
