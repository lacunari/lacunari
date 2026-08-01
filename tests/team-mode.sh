#!/usr/bin/env bash
# tests/team-mode.sh — prove team mode enforces what it claims.
#
# Run via tests/run-all.sh, or standalone against a TEST database:
#   LAC_TEST_DSN='postgres://postgres:pw@localhost:5432/postgres' tests/team-mode.sh
#
# ⚠ Creates and drops Postgres roles and databases. Never point it at production.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db_team lac_test_team)" || { echo "✗ could not create the team test database" >&2; exit 1; }
export PATH="$REPO/bus:$REPO/tasks:$REPO/identity:$REPO/bin:$PATH"
export LAC_ADMIN_DSN="$DSN"

SUF="$$"
M="t_member_$SUF"
O="t_operator_$SUF"

cleanup() {
  lac-admin revoke "$M" >/dev/null 2>&1
  lac-admin revoke "$O" >/dev/null 2>&1
  psql "$DSN" -qc "DROP ROLE IF EXISTS $M;" >/dev/null 2>&1
  psql "$DSN" -qc "DROP ROLE IF EXISTS $O;" >/dev/null 2>&1
}
trap cleanup EXIT

q() { psql "$DSN" -tAqc "$1"; }

suite "TEAM MODE — setup"
ok "team mode self-check passes" lac-admin check
MDSN="$(lac-admin adduser "$M" --perms research 2>&1 | grep -o "postgres://$M:[^']*")"
ODSN="$(lac-admin adduser "$O" --perms '*' --admin 2>&1 | grep -o "postgres://$O:[^']*")"
[ -n "$MDSN" ] && _pass "adduser issues a usable DSN" || _fail "adduser issues a usable DSN"
[ -n "$ODSN" ] && _pass "adduser --admin works" || _fail "adduser --admin works"
contains "the DSN is not loopback-mangled" "@localhost:" "$MDSN"

q "INSERT INTO lac_tasks(title,lane_tag) VALUES ('tm-research','research'),('tm-deploy','deploy');" >/dev/null
RID="$(q "SELECT id FROM lac_tasks WHERE title='tm-research';")"
DID="$(q "SELECT id FROM lac_tasks WHERE title='tm-deploy';")"

suite "TEAM MODE — lane enforcement"
shell_ok   "member claims its own lane"        "LAC_DSN='$MDSN' LAC_NAME=$M ctask claim $RID"
shell_deny "member refused another lane"       "LAC_DSN='$MDSN' LAC_NAME=$M ctask claim $DID"
contains   "refusal names the lane"            "not permitted on lane 'deploy'" \
           "$(LAC_DSN="$MDSN" LAC_NAME="$M" ctask claim "$DID" 2>&1)"
shell_deny "member cannot widen own perms"     "psql '$MDSN' -c \"UPDATE lac_agents SET permissions='{*}' WHERE agent_name='$M';\""
shell_deny "member is not an operator"         "psql '$MDSN' -tAc 'SELECT 1 WHERE lac_is_operator();' | grep -q 1"
shell_ok   "operator is an operator"           "psql '$ODSN' -tAc 'SELECT 1 WHERE lac_is_operator();' | grep -q 1"
shell_ok   "operator releases another's claim" "psql '$ODSN' -c \"UPDATE lac_tasks SET state='open', owner=NULL WHERE id=$RID;\" | grep -q 'UPDATE 1'"

suite "TEAM MODE — identity"
LAC_DSN="$MDSN" LAC_NAME="somebody-else" csend "#t$SUF" "tm-spoof" >/dev/null 2>&1
eq "sender cannot be spoofed" "$M" "$(q "SELECT sender FROM lac_messages WHERE msg='tm-spoof';")"
contains "csend reports the real sender" "sent as $M" \
         "$(LAC_DSN="$MDSN" LAC_NAME="somebody-else" csend "#t$SUF" "tm-spoof2" 2>/dev/null)"
LAC_DSN="$MDSN" LAC_NAME="$M" ctask add research "tm-raised" "d" 5 >/dev/null 2>&1
eq "raised_by is stamped" "$M" "$(q "SELECT raised_by FROM lac_tasks WHERE title='tm-raised';")"

suite "TEAM MODE — audit"
eq         "audit records the real actor" "1" \
           "$(q "SELECT count(*) FROM lac_audit WHERE actor='$M' LIMIT 1;" | head -1 | sed 's/^0$/0/;s/^[1-9].*/1/')"
shell_deny "member cannot delete the audit"  "psql '$MDSN' -c 'DELETE FROM lac_audit;'"
shell_deny "member cannot rewrite the audit" "psql '$MDSN' -c \"UPDATE lac_audit SET actor='nobody';\""
psql "$MDSN" -qc "INSERT INTO lac_audit(actor,table_name,action) VALUES ('someone-else','x','FORGED');" >/dev/null 2>&1
eq "forged audit rows carry the real actor" "0" \
   "$(q "SELECT count(*) FROM lac_audit WHERE actor='someone-else';")"

suite "TEAM MODE — revocation"
psql "$MDSN" -c "SELECT pg_sleep(20);" >/dev/null 2>&1 &
sleep 1
eq "member has a live session" "1" "$(q "SELECT count(*) FROM pg_stat_activity WHERE usename='$M';")"
lac-admin revoke "$M" >/dev/null 2>&1
sleep 1
eq "revoke terminates live sessions" "0" "$(q "SELECT count(*) FROM pg_stat_activity WHERE usename='$M';")"
shell_deny "revoked member cannot reconnect" "psql '$MDSN' -tAc 'SELECT 1'"
eq "their history survives" "$M" "$(q "SELECT sender FROM lac_messages WHERE msg='tm-spoof';")"
wait 2>/dev/null

report
