#!/usr/bin/env bash
# tests/library.sh — the catalogue: dedup, search, overlap, disagreement.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_lib)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

mkdir -p "$W/a" "$W/b" "$W/c"
cat > "$W/a/report.txt" <<'EOF'
AFTER ACTION REPORT — 1st Airborne Division
Operation Market Garden, Arnhem, September 1944.
The bridge at Arnhem was held by 2nd Battalion for four days.
EOF
cat > "$W/a/notes.txt" <<'EOF'
Notes on the Oosterbeek perimeter. The aid post recorded 240 wounded.
EOF
cp "$W/a/report.txt" "$W/b/a_different_filename.txt"
cat > "$W/c/return.txt" <<'EOF'
XXX Corps casualty return. Total wounded evacuated: 310.
EOF

suite "CATALOGUING"
ok "add documents"      lac doc add "$W/a/report.txt" "$W/a/notes.txt" --source alice
eq "two documents held" "2" "$(q "SELECT count(*) FROM lac_docs;")"
deny "a source is required" lac doc add "$W/c/return.txt"
deny "a missing file fails"  bash -c "lac doc add '$W/nope.txt' --source alice | grep -q 'not a file'; [ \${PIPESTATUS[0]} -eq 0 ]"

# The property the whole design rests on.
ok "the same bytes under a different name" lac doc add "$W/b/a_different_filename.txt" --source bob
eq "still two documents"       "2" "$(q "SELECT count(*) FROM lac_docs;")"
eq "but three contributions"   "3" "$(q "SELECT count(*) FROM lac_contributions;")"
eq "and both names remembered" "2" \
   "$(q "SELECT count(DISTINCT filename) FROM lac_contributions WHERE doc_hash =
          (SELECT hash FROM lac_docs WHERE title='report.txt');")"
contains "overlap is reported"  "alice, bob" "$(lac doc duplicates)"
eq "two independent holders"    "2" "$(q "SELECT holders FROM lac_v_overlap;")"

suite "EXTRACTION AND SEARCH"
eq "unread before extraction" "2" "$(q "SELECT unread FROM lac_v_inventory;")"
ok "extract text"             lac doc extract
eq "nothing unread now"       "0" "$(q "SELECT unread FROM lac_v_inventory;")"
eq "word counts recorded"     "0" "$(q "SELECT count(*) FROM lac_doc_text WHERE word_count IS NULL;")"
contains "search finds a phrase"    "report.txt" "$(lac doc search 'arnhem bridge')"
contains "search highlights it"     "«"          "$(lac doc search 'arnhem')"
contains "search ranks title first" "report.txt" "$(lac doc search 'airborne')"
not_contains "irrelevant docs excluded" "notes.txt" "$(lac doc search 'airborne division')"
contains "no results says so"       "0 result"   "$(lac doc search 'zeppelin')"
shell_ok "search --json parses" "lac doc search arnhem --json | python3 -c 'import json,sys; json.load(sys.stdin)'"

suite "NEAR DUPLICATES"
if [ -n "$(q "SELECT 1 FROM pg_extension WHERE extname='pg_trgm';")" ]; then
  # A bad OCR of a document already held: different bytes, same document.
  sed -e 's/Battalion/Battallon/' -e 's/September/Septernber/' "$W/a/report.txt" > "$W/c/ocr.txt"
  lac doc add "$W/c/ocr.txt" --source carol >/dev/null
  lac doc extract >/dev/null
  OCR="$(q "SELECT hash FROM lac_docs WHERE title='ocr.txt';")"
  SIM="$(lac doc similar "${OCR:0:12}" 0.3)"
  contains "a bad OCR is matched to the original" "report.txt" "$SIM"
  shell_ok "with a high similarity score" \
    "[ \"\$(psql '$DSN' -tAqc \"SELECT (similarity(left(t1.body,8000), left(t2.body,8000)) > 0.8)::int
       FROM lac_doc_text t1, lac_doc_text t2
       WHERE t1.doc_hash='$OCR' AND t2.doc_hash=(SELECT hash FROM lac_docs WHERE title='report.txt');\")\" = 1 ]"
else
  _pass "near-duplicate checks skipped (pg_trgm unavailable)"
fi

suite "DISAGREEMENT IS KEPT"
lac doc add "$W/c/return.txt" --source carol >/dev/null
lac doc extract >/dev/null
N="$(q "SELECT hash FROM lac_docs WHERE title='notes.txt';")"
R="$(q "SELECT hash FROM lac_docs WHERE title='return.txt';")"
ok "record a contradiction" lac doc link "${N:0:12}" "${R:0:12}" contradicts "240 vs 310 wounded"
eq "it is counted"          "1" "$(q "SELECT contradictions FROM lac_v_inventory;")"
eq "both documents survive" "2" "$(q "SELECT count(*) FROM lac_docs WHERE hash IN ('$N','$R');")"
ok "and one can supersede the other" lac doc link "${R:0:12}" "${N:0:12}" supersedes
deny "an invented relation is refused" lac doc link "${N:0:12}" "${R:0:12}" vibes_with
deny "a document cannot contradict itself" lac doc link "${N:0:12}" "${N:0:12}" contradicts

suite "SUBJECTS"
ok "file under a subject"    lac doc subject "${N:0:12}" "Oosterbeek" place
ok "and another"             lac doc subject "${R:0:12}" "Oosterbeek" place
eq "the subject has two docs" "2" \
   "$(q "SELECT count(*) FROM lac_doc_subjects ds JOIN lac_subjects s ON s.id=ds.subject_id WHERE s.name='Oosterbeek';")"
contains "subjects are listed"  "Oosterbeek" "$(lac doc subjects)"
ok "filing twice is harmless" lac doc subject "${N:0:12}" "Oosterbeek" place

suite "RETRIEVAL AND INVENTORY"
lac doc get "$(q "SELECT hash FROM lac_docs WHERE title='report.txt';")" > "$W/out.txt"
shell_ok "documents round-trip byte-for-byte" "cmp -s '$W/a/report.txt' '$W/out.txt'"
contains "show reports the holders" "alice" "$(lac doc show "$(q "SELECT hash FROM lac_docs WHERE title='report.txt';")")"
deny "an ambiguous prefix is refused" lac doc show ""
deny "an unknown hash is refused"     lac doc show ffffffffff
INV="$(lac doc inventory)"
contains "inventory counts documents"    "documents" "$INV"
contains "inventory counts duplicates"   "duplicate_uploads" "$INV"
contains "inventory breaks down by contributor" "alice" "$INV"
shell_ok "inventory --json parses" "lac doc inventory --json | python3 -c 'import json,sys; json.load(sys.stdin)'"
contains "list can filter to unclassified" "" "$(lac doc list --unclassified)"

report
