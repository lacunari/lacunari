#!/usr/bin/env bash
# tests/merge.sh — the one case path locks cannot prevent.
#
# Locks mean two workers on ONE board cannot both hold a file. This is for two
# federated peers, work done offline, or a line that diverged and now wants to
# converge — where both sides really did edit from a common base and no lock
# could have stopped it.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_merge)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$REPO/identity:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }
cd "$W" || exit 1
V() { q "SELECT doc_hash FROM lac_contributions WHERE filename='$1' ORDER BY contributed_at DESC LIMIT 1;"; }

mkdir -p src
printf 'def auth(u):\n    return u\n\ndef logout():\n    pass\n' > src/auth.py
ok "a base version" lac doc add src/auth.py --source repo
BASE="$(V src/auth.py)"

suite "NO ANCESTRY MEANS NO MERGE"

# Two unrelated versions must not be merged into something plausible. Saying so
# is a real answer; producing a file is a guess.
printf 'totally different content\n' > src/other.py
ok "an unrelated version" lac doc add src/other.py --source repo
OTHER="$(V src/other.py)"
deny "merging unrelated versions is refused" lac merge "$BASE" "$OTHER" --path src/auth.py
eq "and recorded as unrelated" "unrelated" \
   "$(q "SELECT outcome FROM lac_merges ORDER BY id DESC LIMIT 1;")"
eq "with no result document"   "" \
   "$(q "SELECT COALESCE(result,'') FROM lac_merges ORDER BY id DESC LIMIT 1;")"

suite "ANCESTRY COMES FROM LANDING A CHANGE"

ok "a line" lac line new main
# Two peers edit DIFFERENT functions in the same file, from the same base.
printf 'def auth(u):\n    if not u: raise ValueError\n    return u\n\ndef logout():\n    pass\n' > src/auth.py
ok "ours"   lac doc add src/auth.py --source repo
OURS="$(V src/auth.py)"
printf 'def auth(u):\n    return u\n\ndef logout():\n    session.clear()\n' > src/auth.py
ok "theirs" lac doc add src/auth.py --source repo
THEIRS="$(V src/auth.py)"

# Landing a changeset is where derivation is actually known, so that is where
# the graph gets built.
ok "a change from the base"  lac change new "ours" --line main
C1="$(q "SELECT id FROM lac_changes WHERE title='ours';")"
ok "stage ours" bash -c "lac change stage $C1 src/auth.py '$OURS' >/dev/null"
ok "land it"    lac change land "$C1"
eq "the derivation was recorded" "$BASE" \
   "$(q "SELECT parent_hash FROM lac_doc_parents WHERE child_hash='$OURS';")"

# Give theirs the same parent, as a second peer landing from the same base.
q "INSERT INTO lac_doc_parents(child_hash,parent_hash,path,by_whom)
   VALUES ('$THEIRS','$BASE','src/auth.py','bob');" >/dev/null
eq "and the common ancestor is found" "$BASE" \
   "$(q "SELECT lac_doc_base('$OURS','$THEIRS');")"

suite "A CLEAN THREE-WAY MERGE"

# Different functions changed on each side: this is the case a three-way merge
# exists for, and nothing else in this project could have resolved it.
OUT="$(lac merge "$OURS" "$THEIRS" --path src/auth.py 2>&1)"; RC=$?
eq "it merged"            "0" "$RC"
contains "cleanly"        "merged cleanly" "$OUT"
M="$(q "SELECT result FROM lac_merges WHERE outcome='clean' ORDER BY id DESC LIMIT 1;")"
shell_ok "a result document exists" "[ -n '$M' ]"
# Both changes must survive. A merge that silently keeps one side is worse than
# a conflict, because nobody finds out.
BODY="$(lac doc get "$M")"
contains "our change survived"   "raise ValueError"  "$BODY"
contains "their change survived" "session.clear()"   "$BODY"

# Two parents is what makes it a merge, exactly as in any DAG.
eq "the result has two parents" "2" \
   "$(q "SELECT count(*) FROM lac_doc_parents WHERE child_hash='$M';")"
eq "and both are recorded as merged" "2" \
   "$(q "SELECT count(*) FROM lac_doc_parents WHERE child_hash='$M' AND relation='merged';")"
contains "and the tool is on the record" "merge-file" \
   "$(q "SELECT tool FROM lac_merges WHERE result='$M';")"

# The merged version is an ordinary document, so everything downstream works.
eq "it is a real version" "1" "$(q "SELECT count(*) FROM lac_docs WHERE hash='$M';")"
ok "and diffable against ours" bash -c "lac doc diff '$OURS' '$M' >/dev/null"

suite "A CONFLICT PRODUCES NO VERSION"

# Both sides change the SAME line. diff3 cannot resolve that and neither can we.
printf 'def auth(u):\n    return u.strip()\n' > src/conf.py
ok "a base"   lac doc add src/conf.py --source repo
CB="$(V src/conf.py)"
printf 'def auth(u):\n    return u.lower()\n' > src/conf.py
ok "ours"     lac doc add src/conf.py --source repo
CO="$(V src/conf.py)"
printf 'def auth(u):\n    return u.upper()\n' > src/conf.py
ok "theirs"   lac doc add src/conf.py --source repo
CT="$(V src/conf.py)"
q "INSERT INTO lac_doc_parents(child_hash,parent_hash,path) VALUES
     ('$CO','$CB','src/conf.py'), ('$CT','$CB','src/conf.py');" >/dev/null

BEFORE="$(q "SELECT count(*) FROM lac_docs;")"
deny "a real conflict is refused" \
     env LAC_MERGE_OUT="$W/out.conflicted" lac merge "$CO" "$CT" --path src/conf.py
eq "and recorded as conflicted" "conflicted" \
   "$(q "SELECT outcome FROM lac_merges ORDER BY id DESC LIMIT 1;")"
eq "with the count"  "1" \
   "$(q "SELECT (conflicts > 0)::int::text FROM lac_merges ORDER BY id DESC LIMIT 1;")"
# The schema makes storing a marker-filled file as a version impossible.
eq "no result document"     "" \
   "$(q "SELECT COALESCE(result,'') FROM lac_merges ORDER BY id DESC LIMIT 1;")"
eq "and none was created"   "$BEFORE" "$(q "SELECT count(*) FROM lac_docs;")"
# A human still needs the markers, on disk, not in the library.
shell_ok "markers written for a human" "[ -s '$W/out.conflicted' ]"
contains "with both sides labelled" "ours" "$(cat "$W/out.conflicted")"

deny "the schema forbids a dirty result" bash -c \
  "psql '$DSN' -c \"INSERT INTO lac_merges(ours,theirs,outcome,result) VALUES ('$CO','$CT','conflicted','$CB')\""

suite "FINDING WHAT DIVERGED"

ok "a second line" lac line fork main enterprise
ok "point it elsewhere" bash -c "lac line set enterprise src/auth.py '$THEIRS' --force >/dev/null 2>&1 ||
                                 lac line set enterprise src/auth.py '$THEIRS' >/dev/null 2>&1"
contains "pending lists the divergence" "src/auth.py" "$(lac merge pending)"
eq "and knows a base exists" "true" \
   "$(q "SELECT has_base::text FROM lac_v_mergeable WHERE path='src/auth.py' LIMIT 1;")"

# The convenience form: two lines and a path, no hash lookups.
ok "merge by line names" bash -c "lac merge --line-a main --line-b enterprise src/auth.py >/dev/null"
# Content addressing means merging the same pair again yields the SAME bytes and
# therefore the same hash. Asserting only "exit 0" let a bug through that
# recorded an unrelated document as the result, because the code read back "the
# most recently added row" instead of computing the hash.
eq "the same merge yields the same result" "$M" \
   "$(q "SELECT result FROM lac_merges WHERE path='src/auth.py' AND outcome='clean'
          ORDER BY id DESC LIMIT 1;")"
eq "and the result really is that document" "1" \
   "$(q "SELECT count(*) FROM lac_docs WHERE hash =
          (SELECT result FROM lac_merges WHERE path='src/auth.py' AND outcome='clean'
            ORDER BY id DESC LIMIT 1);")"
contains "log shows the attempts" "clean" "$(lac merge log)"

suite "DRY RUN CHANGES NOTHING"

B2="$(q "SELECT count(*) FROM lac_docs;")"
M2="$(q "SELECT count(*) FROM lac_merges;")"
ok "dry run a clean merge" bash -c "lac merge '$OURS' '$THEIRS' --path src/auth.py --dry-run >/dev/null"
eq "no document created" "$B2" "$(q "SELECT count(*) FROM lac_docs;")"
eq "and nothing recorded" "$M2" "$(q "SELECT count(*) FROM lac_merges;")"

report
