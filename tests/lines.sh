#!/usr/bin/env bash
# tests/lines.sh — version diffs, and product lines that never merge back.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_lines)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }
cd "$W" || exit 1

suite "PATH IS IDENTITY"

# This repository holds seven different files called README.md. Recording only
# the basename collapsed them into one fake version history — so the path, not
# the basename, is what a contribution records.
mkdir -p core enterprise docs
printf '# Core\n' > core/README.md
printf '# Enterprise\n' > enterprise/README.md
printf 'def auth(u):\n    return u\n' > core/auth.py
printf 'def helper(x):\n    return x\n' > core/util.py

ok "add same-named files from different paths" \
   lac doc add core/README.md enterprise/README.md core/auth.py core/util.py --source repo
eq "both READMEs survive as distinct" "2" \
   "$(q "SELECT count(DISTINCT filename) FROM lac_contributions WHERE filename LIKE '%README.md';")"
contains "and the path is what was kept" "core/README.md" \
   "$(q "SELECT string_agg(filename,'|' ORDER BY filename) FROM lac_contributions WHERE filename LIKE '%README.md';")"

suite "VERSIONS AND DIFF"

# Same path, changed contents — a new hash, and the old version does not go away.
printf 'def auth(u):\n    if not u:\n        raise ValueError("no user")\n    return u\n' > core/auth.py
ok "add the changed file" lac doc add core/auth.py --source repo
eq "two versions of that path" "2" \
   "$(q "SELECT count(*) FROM lac_contributions WHERE filename = 'core/auth.py';")"
contains "versions lists them"  "core/auth.py" "$(lac doc versions core/auth.py 2>&1 || true)"
eq "versions finds exactly two" "2" \
   "$(lac doc versions core/auth.py 2>/dev/null | grep -cE '^ [0-9a-f]{12} ')"

# A basename with no slash still resolves when it is unambiguous.
eq "a bare basename resolves too" "2" \
   "$(lac doc versions auth.py 2>/dev/null | grep -cE '^ [0-9a-f]{12} ')"

D="$(lac doc diff core/auth.py 2>&1)"
contains "the diff shows the added line" "raise ValueError" "$D"
contains "and marks it as an addition"   "+" "$D"
# The point of the command: what moved, not that something moved.
contains "unified hunk header present"   "@@" "$D"

A="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='core/auth.py' ORDER BY contributed_at LIMIT 1;")"
B="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='core/auth.py' ORDER BY contributed_at DESC LIMIT 1;")"
ok "explicit two-hash diff works" bash -c "lac doc diff '$A' '$B' | grep -q 'raise ValueError'"
contains "identical versions say so" "identical" "$(lac doc diff "$A" "$A" 2>&1)"
# Piped output must be a clean patch, not ANSI soup.
ok "piped output is a usable patch" bash -c "lac doc diff '$A' '$B' | grep -qE '^\\+.*raise ValueError'"

suite "A PRODUCT LINE"

ok "create the base line"  lac line new base
eq "it holds the indexed files" "1" \
   "$(q "SELECT (count(*) >= 4)::int::text FROM lac_line_docs WHERE line_id=(SELECT id FROM lac_lines WHERE name='base');")"

ok "fork a variant" lac line fork base enterprise-tier
eq "the fork holds the same paths" "0" \
   "$(q "SELECT count(*) FROM lac_line_docs a
          FULL JOIN lac_line_docs b ON b.path=a.path
           AND b.line_id=(SELECT id FROM lac_lines WHERE name='enterprise-tier')
         WHERE a.line_id=(SELECT id FROM lac_lines WHERE name='base')
           AND (a.doc_hash IS DISTINCT FROM b.doc_hash);")"
# The property that makes this cheap: a fork points at bytes that already exist.
eq "and cost no bytes" "0" \
   "$(q "SELECT unique_bytes FROM lac_v_lines WHERE name='enterprise-tier';")"
eq "the parent is recorded" "base" \
   "$(q "SELECT forked_from FROM lac_v_lines WHERE name='enterprise-tier';")"

suite "DIVERGENCE, WITHOUT A MERGE"

# The base gets a security fix. The variant does not.
printf 'def auth(u):\n    if not u:\n        raise ValueError("no user")\n    if len(u) > 64:\n        raise ValueError("too long")\n    return u\n' > core/auth.py
ok "fix the base"        lac doc add core/auth.py --source repo
FIXED="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='core/auth.py' ORDER BY contributed_at DESC LIMIT 1;")"
ok "point base at the fix" lac line set base core/auth.py "$FIXED"

eq "the lines now disagree on that path" "diverged" \
   "$(q "SELECT relation FROM lac_v_line_diff
          WHERE line_a='base' AND line_b='enterprise-tier' AND path='core/auth.py';")"
eq "and agree on everything else" "0" \
   "$(q "SELECT count(*) FROM lac_v_line_diff
          WHERE line_a='base' AND line_b='enterprise-tier'
            AND relation='diverged' AND path <> 'core/auth.py';")"

# The question that rots a product family: we fixed it — did we fix it there?
contains "drift names the unfixed variant" "enterprise-tier" "$(lac line drift)"
contains "and names the path"              "core/auth.py"    "$(lac line drift)"
eq "the parent is flagged as the newer one" "t" \
   "$(q "SELECT parent_is_newer FROM lac_v_line_drift
          WHERE child_line='enterprise-tier' AND path='core/auth.py';")"
# Reported as a candidate, never as an error — a variant may hold an older file
# deliberately, and a tool that calls that a failure gets ignored.
contains "and is phrased as a candidate" "candidates" "$(lac line drift)"

# There is no merge step, and therefore no conflict: you look and you decide.
ok "adopt the fix in the variant" lac line set enterprise-tier core/auth.py "$FIXED"
eq "the drift is gone" "0" \
   "$(q "SELECT count(*) FROM lac_v_line_drift WHERE child_line='enterprise-tier';")"
eq "and the lines agree again" "same" \
   "$(q "SELECT relation FROM lac_v_line_diff
          WHERE line_a='base' AND line_b='enterprise-tier' AND path='core/auth.py';")"

suite "A SHIPPED LINE CAN BE HELD STILL"

ok "freeze it"  lac line freeze enterprise-tier
deny "a frozen line refuses a change" lac line set enterprise-tier core/util.py "$FIXED"
ok "thaw it"    lac line thaw enterprise-tier
ok "and it accepts again" lac line set enterprise-tier core/util.py "$FIXED"

suite "THE LOST UPDATE"

# Two people start from the same version, both edit, both set. This is the case
# git handles with a three-way merge and we handle by refusing to be silent.
BASE="$(q "SELECT doc_hash FROM lac_line_docs d JOIN lac_lines l ON l.id=d.line_id
            WHERE l.name='base' AND d.path='core/util.py';")"
printf 'def helper(x):\n    return x + 1\n' > core/util.py
ok "alice edits"  lac doc add core/util.py --source repo
AV="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='core/util.py' ORDER BY contributed_at DESC LIMIT 1;")"
LAC_NAME=alice lac line set base core/util.py "$AV" >/dev/null 2>&1

printf 'def helper(x):\n    log(x)\n    return x\n' > core/util.py
ok "bob edits from the same base" lac doc add core/util.py --source repo
BV="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='core/util.py' ORDER BY contributed_at DESC LIMIT 1;")"

# Compare-and-swap: bob states what he believed the line held. He is wrong.
deny "a stale compare-and-swap is refused" \
     env LAC_NAME=bob lac line set base core/util.py "$BV" --expect "$BASE"
eq "and the line did not move" "$AV" \
   "$(q "SELECT doc_hash FROM lac_line_docs d JOIN lac_lines l ON l.id=d.line_id
          WHERE l.name='base' AND d.path='core/util.py';")"

# Nothing is ever destroyed — the point is that the loser is recoverable.
eq "every version is still held" "1" \
   "$(q "SELECT (count(*) >= 3)::int::text FROM lac_contributions WHERE filename='core/util.py';")"
contains "and alices change is still readable" "return x + 1" \
   "$(lac doc diff "$BASE" "$AV" 2>&1)"

# Without --expect, clobbering someone else warns on stderr but proceeds — a
# hard refusal by default would break every legitimate single-owner update.
W="$(env LAC_NAME=bob lac line set base core/util.py "$BV" 2>&1)"
contains "an unguarded clobber warns"  "alice" "$W"
eq "and did move the line" "$BV" \
   "$(q "SELECT doc_hash FROM lac_line_docs d JOIN lac_lines l ON l.id=d.line_id
          WHERE l.name='base' AND d.path='core/util.py';")"
# Correct compare-and-swap succeeds.
printf 'def helper(x):\n    return x + 2\n' > core/util.py
ok "add a third"  lac doc add core/util.py --source repo
CV="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='core/util.py' ORDER BY contributed_at DESC LIMIT 1;")"
ok "a correct compare-and-swap is accepted" \
   env LAC_NAME=bob lac line set base core/util.py "$CV" --expect "$BV"

suite "ONLY-IN-ONE"

printf 'def billing(x):\n    return x\n' > enterprise/billing.py
ok "add a variant-only file" lac doc add enterprise/billing.py --source repo
H="$(q "SELECT doc_hash FROM lac_contributions WHERE filename='enterprise/billing.py';")"
ok "put it in the variant only" lac line set enterprise-tier enterprise/billing.py "$H"
eq "it shows as only in that line" "only_in_b" \
   "$(q "SELECT relation FROM lac_v_line_diff
          WHERE line_a='base' AND line_b='enterprise-tier' AND path='enterprise/billing.py';")"
contains "list shows the family" "enterprise-tier" "$(lac line list)"

report
