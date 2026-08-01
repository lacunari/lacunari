#!/usr/bin/env bash
# tests/executor.sh — the program that actually changes the code.
#
# Everything else turns an objective into claimable, path-locked, budgeted
# tasks. This is the executor contract that hands one to something autonomous,
# so the assertions are mostly about what it REFUSES to do.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_exec)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="evan"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }
EX="$REPO/executors/openhands"

# A stand-in that records exactly what it was handed. Testing against the real
# OpenHands would mean a network, an API key and a machine we are willing to let
# it edit — none of which belong in a test suite.
cat > "$W/stub" <<'EOF'
#!/usr/bin/env bash
F=""; ARGS="$*"
while [ $# -gt 0 ]; do case "$1" in -f) F="$2"; shift 2;; *) shift;; esac; done
echo "ARGS: $ARGS"
cat "$F"
echo "Accumulated cost: \$0.0100"
echo "total cost: \$0.0417"
exit "${STUB_RC:-0}"
EOF
chmod +x "$W/stub"
run() { printf '%s' "$2" | LAC_OPENHANDS_BIN="$W/stub" "$EX" "${@:3}"; }

suite "IT REFUSES BEFORE IT RUNS"

# Headless OpenHands executes every action without confirmation. Acquiring that
# power by merely setting LAC_EXECUTOR would be a foot-gun with a queue
# attached, so it must be acknowledged explicitly.
OUT="$(printf 'do a thing' | LAC_OPENHANDS_BIN="$W/stub" "$EX" --title t 2>&1)"; RC=$?
eq "unacknowledged is refused, not errored" "2" "$RC"
contains "and says why" "without confirmation" "$OUT"
contains "and how to proceed" "LAC_OPENHANDS_YES=1" "$OUT"

export LAC_OPENHANDS_YES=1
OUT="$(printf 'x' | LAC_OPENHANDS_BIN=/nonexistent "$EX" --title t 2>&1)"; RC=$?
eq "a missing binary is refused too" "2" "$RC"
# Refused (2) rather than error: an unconfigured executor is a setup problem for
# a human, not a failing task to retry for ever.
contains "naming the override" "LAC_OPENHANDS_BIN" "$OUT"

OUT="$(printf 'x' | LAC_OPENHANDS_BIN="$W/stub" LAC_WORKDIR=/no/such/dir "$EX" --title t 2>&1)"; RC=$?
eq "a bad workdir is refused" "2" "$RC"

suite "WHAT THE AGENT IS TOLD"

OUT="$(run x 'Port the /billing endpoint.' --title 'Port billing' --lane build)"
contains "the title"  "Port billing"   "$OUT"
contains "the detail" "/billing"       "$OUT"
# "Done" must mean the same thing to the agent and to whoever reviews it.
contains "a definition of done" "state briefly what you changed" "$OUT"
contains "and permission to stop"  "rather than guessing"          "$OUT"

# The role brief for the lane, so `ctask add backend "…"` gets the backend
# brief without anyone wiring it up.
mkdir -p "$W/roles"; printf 'You are the TEST ROLE brief.\n' > "$W/roles/build.md"
OUT="$(CROLE_DIR="$W/roles" run x 'anything' --title t --lane build)"
contains "the role brief for the lane" "TEST ROLE" "$OUT"
OUT="$(CROLE_DIR="$W/roles" run x 'anything' --title t --lane nosuchlane)"
not_contains "and nothing when there is no brief" "TEST ROLE" "$OUT"

suite "SCOPE COMES FROM THE LOCK"

ok "a task with declared paths" ctask add build 'scoped work' 'do it' 3
T="$(q "SELECT id FROM lac_tasks WHERE title='scoped work';")"
ok "declare them" bash -c "ctask paths $T src/api/billing.py src/api/router.py >/dev/null"
OUT="$(run x 'anything' --title t --task-id "$T")"
contains "the declared paths are handed over" "src/api/billing.py" "$OUT"
contains "framed as scope"                    "Stay inside those files" "$OUT"
# A task with no declaration must not get an empty scope block that reads as
# "you may touch nothing".
ok "a task without paths" ctask add build 'unscoped' 'do it' 3
U="$(q "SELECT id FROM lac_tasks WHERE title='unscoped';")"
OUT="$(run x 'anything' --title t --task-id "$U")"
not_contains "no scope block when nothing was declared" "Stay inside those files" "$OUT"

suite "THE DETAIL IS DATA, NOT SHELL"

# A task detail is user input and reaches this from a queue anyone can write to.
# It is passed as a FILE, never as a shell argument, so quotes, newlines and
# command substitution stay literal.
EVIL='Fix $(touch '"$W"'/pwned) and `touch '"$W"'/pwned2` and "quotes" and $HOME'
OUT="$(run x "$EVIL" --title t)"
shell_ok "no command substitution ran"  "[ ! -e '$W/pwned' ] && [ ! -e '$W/pwned2' ]"
contains "and it reached the agent verbatim" 'touch' "$OUT"
contains "including the dollar sign"         '$HOME' "$OUT"

suite "COST AND FAILURE"

C="$W/cost"
printf 'x' | LAC_OPENHANDS_BIN="$W/stub" LAC_COST_FILE="$C" "$EX" --title t >/dev/null 2>&1
# The total is printed last; taking the first would report the opening step's
# cost as the whole run.
contains "the LAST cost is recorded, not the first" "41700" "$(cat "$C" 2>/dev/null)"

OUT="$(printf 'x' | STUB_RC=7 LAC_OPENHANDS_BIN="$W/stub" "$EX" --title t 2>&1)"; RC=$?
eq "a failing run fails"     "7" "$RC"
contains "and says what happened" "exited 7" "$OUT"
# Exit codes are undocumented upstream, so a non-zero code is reported rather
# than guessed at — blocking the task with the message, which is recoverable.
# Silently calling a failed run "done" is not.
not_contains "and never claims success" "exit 0" "$OUT"

report
