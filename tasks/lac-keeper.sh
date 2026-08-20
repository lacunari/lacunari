#!/usr/bin/env bash
# lac-keeper.sh — the janitor. Pure SQL, no LLM, cheap. Run from cron every 5m:
#
#   */5 * * * * LAC_DSN='...' /path/to/lacunari/tasks/lac-keeper.sh
#
# Four jobs:
#   (a) release claimed tasks whose heartbeat went stale (>LAC_LEASE_MIN, default 20m)
#   (b) post a DEDUPED nag about tasks left unclaimed >15m — only when the stale
#       set CHANGES, otherwise at most once an hour
#   (c) escalate to a human, on a 30m/2h/6h backoff, any task that is blocked or
#       is high-priority and still unclaimed (see LAC_ESCALATE_CMD below)
#   (d) append a health line to the log
#
# ── Why (b) and (c) exist ────────────────────────────────────────────────────
# This keeper used to send the same nag on every run: 172 messages in 24 hours
# carrying 11 distinct bodies, which buried a real human message on the bus.
# Meanwhile a priority-1 outage sat blocked for hours — an agent had diagnosed it
# and escalated five times, but every escalation landed on a bus nobody was
# reading, because a message on a bus is not a person.
#
# Both fixes are the same idea: NOISE IS NOT URGENCY. The bus gets deduplicated
# nags so a real message stays visible; humans get real escalations somewhere
# they actually look. A keeper that cries wolf every five minutes has no way left
# to say "this one is actually on fire."
#
# ── Configuration ────────────────────────────────────────────────────────────
#   LAC_DSN             the database (see lib/lacdb.sh)
#   LAC_COORDINATOR     who gets named in the bus nag        (default: nobody)
#   LAC_ESCALATE_CMD    command run with the escalation text on stdin.
#                         Unset = escalate to the bus only, which is exactly the
#                         failure mode described above — set it to something that
#                         reaches a human. Examples:
#                           LAC_ESCALATE_CMD='mail -s "lacunari" me@example.com'
#                           LAC_ESCALATE_CMD='/usr/local/bin/notify-telegram'
#   LAC_LEASE_MIN       stale-claim lease in minutes         (default: 20)
#   LAC_STATE_DIR       nag/escalation state + log           (default: ~/.lacunari)
set -u
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do L="$(readlink "$SELF")"; case "$L" in /*) SELF="$L";; *) SELF="$(dirname "$SELF")/$L";; esac; done
REPO="$(cd "$(dirname "$SELF")/.." && pwd)"
# shellcheck source=lib/lacdb.sh
. "${LAC_LIB:-$REPO/lib/lacdb.sh}"
export PATH="$REPO/bus:$REPO/tasks:$PATH"

export LAC_NAME="${LAC_NAME:-lac-keeper}"
STATE_DIR="${LAC_STATE_DIR:-$HOME/.lacunari}"
LOG="${LAC_KEEPER_LOG:-$STATE_DIR/keeper.log}"
STATE="$STATE_DIR/keeper-state"
LEASE_MIN="${LAC_LEASE_MIN:-20}"
COORDINATOR="${LAC_COORDINATOR:-}"
MAX_ESC_PER_RUN=5   # blast-radius guard: a mass-block event must not fire a storm

mkdir -p "$STATE_DIR"
[ -f "$STATE" ] || : > "$STATE"

TS="$(date '+%Y-%m-%d %H:%M:%S')"
NOW="$(date +%s)"

# ── state: one fact per line, "<key> <stage-or-hash> <epoch>" ────────────────
# Losing this file is safe by design: escalation restarts at stage 1 (one
# message). It never replays a backlog.
st_get() { awk -v k="$1" '$1==k {print $2, $3; exit}' "$STATE" 2>/dev/null; }
st_put() {
  local tmp; tmp="$(mktemp "${STATE}.XXXXXX")" || return 0
  { awk -v k="$1" '$1!=k' "$STATE" 2>/dev/null; printf '%s %s %s\n' "$1" "$2" "$3"; } > "$tmp" \
    && mv -f "$tmp" "$STATE" || rm -f "$tmp"
}
st_del() {
  local tmp; tmp="$(mktemp "${STATE}.XXXXXX")" || return 0
  if awk -v k="$1" '$1!=k' "$STATE" > "$tmp" 2>/dev/null; then mv -f "$tmp" "$STATE"; else rm -f "$tmp"; fi
}

backoff_secs()    { case "$1" in 0) echo 0;; 1) echo 1800;; 2) echo 7200;; *) echo 21600;; esac; }
next_wait_label() { case "$1" in 1) echo "30m";; 2) echo "2h";; *) echo "6h";; esac; }
human_age() { local m="${1:-0}"; [[ "$m" =~ ^[0-9]+$ ]] || m=0; if [ "$m" -ge 60 ]; then printf '%dh %dm' $((m/60)) $((m%60)); else printf '%dm' "$m"; fi; }

escalate() {  # escalation text on stdin
  if [ -n "${LAC_ESCALATE_CMD:-}" ]; then
    eval "$LAC_ESCALATE_CMD" || true
  else
    # No human channel configured — the bus is all we have. This is the weak path.
    csend "#general" "$(cat)" >/dev/null 2>&1 || true
  fi
}

# ── (a) release stale claims ─────────────────────────────────────────────────
RELEASED="$(sq1 "UPDATE lac_tasks
                    SET state='open', owner=NULL, claimed_at=NULL, heartbeat_at=NULL, updated_at=now()
                  WHERE state='claimed'
                    AND COALESCE(heartbeat_at, claimed_at) < now() - (:'lease' || ' minutes')::interval
              RETURNING id;" -v lease="$LEASE_MIN")" || exit 1
N_REL=0; [ -n "$RELEASED" ] && N_REL="$(printf '%s\n' "$RELEASED" | grep -c .)"

# ── (a2) reap stale standalone path holds ────────────────────────────────────
# Same lease, same shape as (a) — a hold IS the claim (there is no separate
# "declared but not yet claimed" state to fall back to the way a task has), so
# a dead holder's path is simply released rather than reset to some other
# state. Guarded because schema/022_path_claims.sql is an optional layer.
N_REL_PATHS=0
if [ -n "$(sq1 "SELECT to_regclass('public.lac_path_claims');" 2>/dev/null)" ]; then
  RELEASED_PATHS="$(sq1 "DELETE FROM lac_path_claims
                            WHERE heartbeat_at < now() - (:'lease' || ' minutes')::interval
                        RETURNING path;" -v lease="$LEASE_MIN")" || RELEASED_PATHS=""
  [ -n "$RELEASED_PATHS" ] && N_REL_PATHS="$(printf '%s\n' "$RELEASED_PATHS" | grep -c .)"
fi

# ── (b) deduplicated nag ─────────────────────────────────────────────────────
OLD="$(sq1 "SELECT '#'||id||' ['||COALESCE(lane_tag,'no-lane')||' p'||priority||'] '||left(title,70)
              FROM lac_tasks
             WHERE state='open' AND created_at < now() - interval '15 minutes'
             ORDER BY priority ASC, created_at ASC;")" || exit 1

NAG_NOTE="nag=none"
if [ -n "$OLD" ]; then
  N_OLD="$(printf '%s\n' "$OLD" | grep -c .)"
  HASH="$(printf '%s' "$OLD" | cksum | cut -d' ' -f1)"
  read -r LAST_HASH LAST_AT <<<"$(st_get NAG)" || true
  LAST_HASH="${LAST_HASH:-}"; LAST_AT="${LAST_AT:-0}"
  WHY=""
  if   [ "$HASH" != "$LAST_HASH" ];       then WHY="stale-set changed"
  elif [ $(( NOW - LAST_AT )) -ge 3600 ]; then WHY="60m reminder"
  fi
  if [ -n "$WHY" ]; then
    csend "#general" "$(printf '%s⏰ %s open task(s) unclaimed >15m (%s) — claim them or reassign:\n%s' \
      "${COORDINATOR:+@$COORDINATOR }" "$N_OLD" "$WHY" "$OLD")" >/dev/null 2>&1 || true
    st_put NAG "$HASH" "$NOW"
    NAG_NOTE="nag=sent($WHY)"
  else
    NAG_NOTE="nag=deduped"
  fi
else
  st_del NAG
fi

# ── (c) escalate to a human ──────────────────────────────────────────────────
# Fields are separated by US (0x1f), NOT tab. Tab is IFS whitespace, so bash
# COLLAPSES runs of it — a task with an empty blocker (i.e. every open p1 task)
# would parse one field short and escalate with the age in the detail slot.
# A non-whitespace separator preserves empty fields.
ESC_ROWS="$(sq1 "
  SELECT id||E'\037'||state||E'\037'||COALESCE(lane_tag,'no-lane')||E'\037'||priority
      ||E'\037'||COALESCE(replace(left(title,140),   E'\n',' '), '(untitled)')
      ||E'\037'||COALESCE(replace(left(blocker,300), E'\n',' '), '')
      ||E'\037'||COALESCE(replace(CASE WHEN length(detail) > 1500
                                     THEN left(detail,1500)||' […truncated]'
                                     ELSE detail END, E'\n',' '), '')
      ||E'\037'||GREATEST(0, (EXTRACT(EPOCH FROM (now()-created_at))/60)::int)
    FROM lac_tasks
   WHERE state='blocked'
      OR (state='open' AND priority <= 1 AND created_at < now() - interval '30 minutes')
   ORDER BY (state='blocked') DESC, priority ASC, created_at ASC;")" || exit 1

N_ESC=0
if [ -n "$ESC_ROWS" ]; then
  # herestring, not a pipe, so N_ESC survives the loop
  while IFS=$'\037' read -r TID TSTATE TLANE TPRIO TTITLE TBLOCK TDETAIL TAGE; do
    [ -z "${TID:-}" ] && continue
    [ "$N_ESC" -ge "$MAX_ESC_PER_RUN" ] && break
    read -r STAGE LAST <<<"$(st_get "ESC:$TID")" || true
    STAGE="${STAGE:-0}"; LAST="${LAST:-0}"
    if [ "$STAGE" -gt 0 ] && [ $(( NOW - LAST )) -lt "$(backoff_secs "$STAGE")" ]; then continue; fi

    ACTION="${TDETAIL:-}"
    [ -z "$ACTION" ] && ACTION="(no detail recorded — a human needs to triage task #$TID)"
    if [ -n "${TBLOCK:-}" ]; then REASON="BLOCKER: $TBLOCK"
    else REASON="$(printf 'p%s and still OPEN after %s — nobody has claimed it.' "$TPRIO" "$(human_age "$TAGE")")"
    fi

    printf '🚨 LACUNARI ESCALATION #%s — task #%s %s [%s p%s], open %s\n\n%s\n\n%s\n\nHUMAN ACTION NEEDED:\n%s\n\nNo agent can clear this. Next nudge in %s; it stops the moment the task is claimed or done (ctask claim %s / ctask done %s).\n' \
      "$((STAGE+1))" "$TID" "$(printf '%s' "$TSTATE" | tr '[:lower:]' '[:upper:]')" "$TLANE" "$TPRIO" \
      "$(human_age "$TAGE")" "$TTITLE" "$REASON" "$ACTION" \
      "$(next_wait_label "$((STAGE+1))")" "$TID" "$TID" | escalate

    st_put "ESC:$TID" "$((STAGE+1))" "$NOW"
    N_ESC=$(( N_ESC + 1 ))
  done <<< "$ESC_ROWS"
fi

# Forget escalation state for tasks that left blocked/open, so a task that comes
# back later starts a fresh backoff instead of inheriting a stale one.
PRUNE_KEEP="$(printf '%s\n' "$ESC_ROWS" | awk -F'\037' 'NF && $1 ~ /^[0-9]+$/ {print "ESC:"$1}')"
PTMP="$(mktemp "${STATE}.XXXXXX")" || PTMP=""
if [ -n "$PTMP" ]; then
  if awk -v live="$PRUNE_KEEP" '
        BEGIN { n=split(live, a, "\n"); for (i=1;i<=n;i++) if (a[i] != "") keep[a[i]]=1 }
        $1 !~ /^ESC:/ { print; next }
        ($1 in keep)  { print }
      ' "$STATE" > "$PTMP" 2>/dev/null
  then mv -f "$PTMP" "$STATE"; else rm -f "$PTMP"; fi
fi

# ── (d) health line ──────────────────────────────────────────────────────────
SUMMARY="$(sq1 "SELECT 'open='||count(*) FILTER (WHERE state='open')
                    ||' claimed='||count(*) FILTER (WHERE state='claimed')
                    ||' blocked='||count(*) FILTER (WHERE state='blocked')
                    ||' done='||count(*) FILTER (WHERE state='done')
                  FROM lac_tasks;")"
# The database, in every line. STATE_DIR is keyed to $HOME, not to the
# connection, so a keeper run against a TEST database appends to the same log as
# the production one — and a line reading "open=2 released=1" is then
# indistinguishable from real activity. That happened: sixteen test-run lines
# landed in a soak log and looked like the keeper doing real work.
DBNAME="$(sq1 'SELECT current_database()' 2>/dev/null || echo '?')"
echo "$TS  db=$DBNAME ${SUMMARY:-open=? claimed=? blocked=? done=?} released=$N_REL holds_reaped=$N_REL_PATHS $NAG_NOTE esc=$N_ESC" >> "$LOG"
