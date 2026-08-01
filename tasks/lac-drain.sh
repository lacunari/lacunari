#!/usr/bin/env bash
# lac-drain.sh — run queued tasks with no session in the loop.
#
# One task per run, cheap and silent when the lane is empty. Run from cron:
#
#   */10 * * * * LAC_DSN='...' LAC_EXECUTOR=/path/to/executor \
#                /path/to/lacunari/tasks/lac-drain.sh
#
# Each run:
#   1. find the top-priority OPEN task in LAC_DRAIN_LANE
#   2. claim it atomically (lose the race to another drainer → exit quietly)
#   3. hand it to LAC_EXECUTOR
#   4. resolve it by the executor's exit code
#   5. no open task → exit without spending anything
#
# ── THE EXECUTOR CONTRACT ────────────────────────────────────────────────────
# LAC_EXECUTOR is any program. It receives:
#
#   argv:   --task-id <id> --lane <lane> --title <title>
#   stdin:  the task's detail (the prompt/instructions)
#   env:    LAC_TASK_ID, LAC_TASK_LANE, LAC_TASK_TITLE, plus your own
#
# It must exit:
#   0   success            → task marked done, stdout (first 500 chars) saved as the result
#   2   refused / budget   → task marked blocked, kept for a human, NOT retried
#   *   error              → task marked blocked with the message, so it never vanishes
#
# See executors/ for working examples (a Claude Code executor and a shell one).
# Without LAC_EXECUTOR set, this script does nothing but say so — there is no
# default model, no default vendor, no default spend.
#
# ── Configuration ────────────────────────────────────────────────────────────
#   LAC_EXECUTOR        the program above                    (required)
#   LAC_DRAIN_LANE      lane to drain                        (default: auto)
#   LAC_DRAIN_NAME      identity used to claim               (default: lac-drain)
#   LAC_DRAIN_TIMEOUT   seconds before the executor is killed (default: 900)
#   LAC_STATE_DIR       lock + log                           (default: ~/.lacunari)
set -u
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do L="$(readlink "$SELF")"; case "$L" in /*) SELF="$L";; *) SELF="$(dirname "$SELF")/$L";; esac; done
REPO="$(cd "$(dirname "$SELF")/.." && pwd)"
# shellcheck source=lib/lacdb.sh
. "${LAC_LIB:-$REPO/lib/lacdb.sh}"
export PATH="$REPO/tasks:$REPO/bus:$PATH"

LANE="${LAC_DRAIN_LANE:-auto}"
EXECUTOR="${LAC_EXECUTOR:-}"
TIMEOUT="${LAC_DRAIN_TIMEOUT:-900}"
STATE_DIR="${LAC_STATE_DIR:-$HOME/.lacunari}"
LOG="${LAC_DRAIN_LOG:-$STATE_DIR/drain.log}"
export LAC_NAME="${LAC_DRAIN_NAME:-lac-drain}"

mkdir -p "$STATE_DIR"
log() { printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

if [ -z "$EXECUTOR" ]; then
  echo "✗ LAC_EXECUTOR is not set — nothing to run tasks with." >&2
  echo "  See executors/ for examples, then: export LAC_EXECUTOR=/path/to/executor" >&2
  exit 3
fi
if [ ! -x "$EXECUTOR" ]; then
  echo "✗ LAC_EXECUTOR is not executable: $EXECUTOR" >&2; exit 3
fi

# Single-flight: two overlapping drains would double-spend on the same lane.
# `mkdir` is atomic everywhere; flock is not (absent on macOS/BSD), and using it
# unguarded made this script exit silently on every run rather than lock.
LOCK="$STATE_DIR/drain.lock.d"
if ! mkdir "$LOCK" 2>/dev/null; then
  # A stale lock (from a killed run) must not wedge the lane forever.
  if [ -f "$LOCK/pid" ] && ! kill -0 "$(cat "$LOCK/pid" 2>/dev/null)" 2>/dev/null; then
    log "removing stale lock from pid $(cat "$LOCK/pid" 2>/dev/null)"
    rm -rf "$LOCK"
    mkdir "$LOCK" 2>/dev/null || exit 0
  else
    exit 0   # another drain is genuinely running
  fi
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT INT TERM

# 1. top open task in the lane
ID="$(sq1 "SELECT id FROM lac_tasks
            WHERE state='open' AND lane_tag = :'lane'
            ORDER BY priority ASC, created_at ASC LIMIT 1;" -v lane="$LANE")" || exit 1
lac_is_int "${ID:-}" || exit 0   # nothing queued — stay silent and free

# 2. claim (atomic; losing the race is normal, not an error)
if ! ctask claim "$ID" >/dev/null 2>&1; then
  log "#$ID no longer claimable (lost the race) — skipping"
  exit 0
fi

TITLE="$(sq1 "SELECT title FROM lac_tasks WHERE id = :id;" -v id="$ID")"
DETAIL="$(sq1 "SELECT COALESCE(detail,'') FROM lac_tasks WHERE id = :id;" -v id="$ID")"
PROMPT="$DETAIL"; [ -z "$PROMPT" ] && PROMPT="$TITLE"
log "claimed #$ID '$TITLE' — handing to $(basename "$EXECUTOR")"

# 3. run it. timeout is a hard stop so one wedged task can't hold the lane forever.
RUNNER=(); command -v timeout >/dev/null 2>&1 && RUNNER=(timeout "$TIMEOUT")
set +e
OUT="$(printf '%s' "$PROMPT" | \
  LAC_TASK_ID="$ID" LAC_TASK_LANE="$LANE" LAC_TASK_TITLE="$TITLE" \
  "${RUNNER[@]}" "$EXECUTOR" --task-id "$ID" --lane "$LANE" --title "$TITLE" 2>&1)"
RC=$?
set -e

# 4. resolve by exit code
case "$RC" in
  0)
    SHORT="$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-500)"
    ctask "done" "$ID" "$SHORT" >/dev/null 2>&1
    log "done #$ID"
    { printf -- '----- #%s output (%s) -----\n' "$ID" "$(date '+%F %T')"
      printf '%s\n' "$OUT"
      printf -- '----- end #%s -----\n' "$ID"; } >> "$LOG"
    ;;
  2)
    REASON="$(printf 'executor refused: %s' "$OUT" | tr '\n' ' ' | cut -c1-180)"
    ctask block "$ID" "$REASON" >/dev/null 2>&1
    log "blocked #$ID — executor refused (rc=2): $OUT"
    ;;
  124)
    ctask block "$ID" "executor timed out after ${TIMEOUT}s" >/dev/null 2>&1
    log "blocked #$ID — timeout after ${TIMEOUT}s"
    ;;
  *)
    REASON="$(printf 'executor error rc=%s: %s' "$RC" "$OUT" | tr '\n' ' ' | cut -c1-180)"
    ctask block "$ID" "$REASON" >/dev/null 2>&1
    log "blocked #$ID — executor error rc=$RC: $OUT"
    ;;
esac

exit 0
