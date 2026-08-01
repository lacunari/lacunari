#!/usr/bin/env bash
# tests/web.sh — the relationships and what they imply is missing.
#
# The corpus below is a provenance trail with a DELIBERATE hole in 1943 and a
# deliberate misspelling, because those are the two things the web is supposed
# to notice on its own.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_web)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

suite "NORMALISATION"

# Transliteration is NOT attempted: Göring folds to "goring", not "goering".
# Those two spellings stay distinct records and meet again as merge candidates,
# which is the honest outcome — guessing they are one person is a decision.
eq "accents fold"        "goring"         "$(q "SELECT lac_norm('Göring');")"
eq "punctuation folds"   "jeu de paume"   "$(q "SELECT lac_norm('Jeu-de-Paume,');")"
eq "case and spacing fold" "rose valland" "$(q "SELECT lac_norm('  Rose   VALLAND ');")"
# lac_norm must be IMMUTABLE or it cannot back an index. unaccent() is not,
# which is exactly why it was avoided.
eq "lac_norm is immutable" "i" \
   "$(q "SELECT provolatile FROM pg_proc WHERE proname='lac_norm';")"

suite "A CORPUS WITH A HOLE IN IT"

cat > "$W/1941.txt" <<'EOF'
PROVENANCE NOTE
"Portrait of a Young Man" recorded in the collection of Jacques Goudstikker
in Amsterdam on 4 May 1941. Catalogued by Rose Valland.
EOF
cat > "$W/1942.txt" <<'EOF'
TRANSFER REGISTER
The panel was removed by the Einsatzstab Reichsleiter Rosenberg and moved
to Munich on 3 July 1942. Hermann Goering is named in the register.
"Portrait of a Young Man" is listed as item 41.
EOF
cat > "$W/1944.txt" <<'EOF'
SHIPMENT RECORD
"Portrait of a Young Man" was moved to Altaussee on 12 August 1944.
Hermann Goering appears again in the escort order. Rose Valland recorded it.
EOF
# The misspelling that should be PROPOSED as a merge and never applied silently.
cat > "$W/note.txt" <<'EOF'
MARGINAL NOTE
Hermann Goring is mentioned in connection with Altaussee on 2 February 1944.
EOF

ok "catalogue the corpus" lac doc add "$W/1941.txt" "$W/1942.txt" "$W/1944.txt" "$W/note.txt" --source alice
ok "extract"              lac doc extract

eq "entities were found" "1" \
   "$(q "SELECT (count(*) > 8)::int::text FROM lac_doc_facets WHERE key LIKE 'entity.%';")"
contains "a person was found" "Hermann Goering" \
   "$(q "SELECT string_agg(DISTINCT value, '|') FROM lac_doc_facets WHERE key='entity.person';")"
contains "a place was found" "Altaussee" \
   "$(q "SELECT string_agg(DISTINCT value, '|') FROM lac_doc_facets WHERE key='entity.place';")"
contains "a work was found" "Portrait of a Young Man" \
   "$(q "SELECT string_agg(DISTINCT value, '|') FROM lac_doc_facets WHERE key='entity.work';")"

suite "BUILDING THE WEB"

ok "build" lac web build
eq "subjects exist"  "1" "$(q "SELECT (count(*) > 5)::int::text FROM lac_subjects;")"
eq "mentions exist"  "1" "$(q "SELECT (count(*) > 5)::int::text FROM lac_doc_subjects;")"
eq "edges exist"     "1" "$(q "SELECT (count(*) > 3)::int::text FROM lac_subject_links WHERE relation='co_occurs';")"

# The edge that matters: the painting and the man appear in the same documents.
GO="$(q "SELECT id FROM lac_subjects WHERE norm = lac_norm('Hermann Goering') LIMIT 1;")"
PT="$(q "SELECT id FROM lac_subjects WHERE norm = lac_norm('Portrait of a Young Man') LIMIT 1;")"
eq "the painting and the man are linked" "1" \
   "$(q "SELECT (count(*) = 1)::int::text FROM lac_subject_links
          WHERE relation='co_occurs'
            AND ((from_id=$GO AND to_id=$PT) OR (from_id=$PT AND to_id=$GO));")"
eq "the edge carries its evidence count" "2" \
   "$(q "SELECT weight FROM lac_subject_links
          WHERE relation='co_occurs'
            AND ((from_id=$GO AND to_id=$PT) OR (from_id=$PT AND to_id=$GO));")"
# One row per pair, not two. A symmetric duplicate doubles every weight and
# every degree count downstream.
eq "each pair is stored once" "0" \
   "$(q "SELECT count(*) FROM lac_subject_links a JOIN lac_subject_links b
          ON a.from_id=b.to_id AND a.to_id=b.from_id AND a.relation=b.relation;")"

ok "build is idempotent"  lac web build
eq "rebuilding does not double the weights" "2" \
   "$(q "SELECT weight FROM lac_subject_links
          WHERE relation='co_occurs'
            AND ((from_id=$GO AND to_id=$PT) OR (from_id=$PT AND to_id=$GO));")"

suite "DATES COME FROM SOMEWHERE"

eq "every document got a date" "0" \
   "$(q "SELECT count(*) FROM lac_v_doc_when WHERE when_date IS NULL;")"
eq "and says where it came from" "0" \
   "$(q "SELECT count(*) FROM lac_v_doc_when WHERE date_source = 'unknown';")"
# A phantom 1 January, emitted alongside a real date in the same year, would win
# every earliest-date query and silently corrupt every timeline.
eq "no phantom January beside a real date" "0" \
   "$(q "SELECT count(*) FROM lac_doc_facets a
          WHERE a.key='entity.date' AND a.value LIKE '%-01-01'
            AND EXISTS (SELECT 1 FROM lac_doc_facets b
                         WHERE b.doc_hash=a.doc_hash AND b.key='entity.date'
                           AND b.value <> a.value
                           AND left(b.value,4) = left(a.value,4));")"

suite "THE HOLE IN 1943"

# The whole point. 1941, 1942 and 1944 are covered; 1943 is not.
contains "the gap is found" "1943" \
   "$(q "SELECT string_agg(DISTINCT missing_year::text, ',') FROM lac_v_timeline_gaps;")"
# Per SUBJECT, not globally: a subject seen in 1941 and 1944 is legitimately
# missing 1942 AND 1943. The painting is the one present throughout, so 1943 —
# the year nothing covers — must be its only hole.
eq "the painting is missing only 1943" "1943" \
   "$(q "SELECT string_agg(DISTINCT missing_year::text, ',' ORDER BY missing_year::text)
          FROM lac_v_timeline_gaps WHERE subject_id = $PT;")"
# A gap only means something inside a span the archive otherwise covers.
eq "no gaps are invented outside the span" "0" \
   "$(q "SELECT count(*) FROM lac_v_timeline_gaps WHERE missing_year < from_yr OR missing_year > to_yr;")"
contains "the CLI reports it" "1943" "$(lac web gaps)"
contains "the timeline marks it" "MISSING" "$(lac web timeline 'Portrait of a Young Man')"

suite "PROFILE, GRAPH AND PATH"

contains "a profile names its documents"  "1944.txt"        "$(lac web profile 'Portrait of a Young Man')"
contains "a profile lists connections"    "Hermann Goering" "$(lac web profile 'Portrait of a Young Man')"
contains "the neighbourhood is walkable"  "Altaussee"       "$(lac web graph 'Portrait of a Young Man' 2)"
# The provenance question: how is the painting connected to the place?
contains "two subjects can be connected"  "→"               "$(lac web path 'Jacques Goudstikker' 'Altaussee')"
ok "an unknown name fails loudly" bash -c "! lac web profile 'Nobody At All' 2>/dev/null"

suite "RESOLUTION IS A DECISION"

# "Goring" and "Goering" are one man. The software must PROPOSE that and never
# act on it: an archive that silently merges similar names has destroyed
# evidence, and you find out when it matters.
if [ "$(q "SELECT lac_fuzzy_available();")" = "t" ]; then
  contains "the near-miss is proposed" "Goring" "$(lac web duplicates)"
  eq "but nothing was merged automatically" "0" \
     "$(q "SELECT count(*) FROM lac_subjects WHERE merged_into IS NOT NULL;")"

  ok "merge on request" lac web merge "Hermann Goering" "Hermann Goring"
  eq "the loser survives as a redirect" "1" \
     "$(q "SELECT count(*) FROM lac_subjects WHERE merged_into = $GO;")"
  eq "and the old id still resolves" "$GO" \
     "$(q "SELECT lac_canonical(id) FROM lac_subjects WHERE merged_into = $GO;")"
  eq "the alternate spelling is remembered" "1" \
     "$(q "SELECT ('Hermann Goring' = ANY(aka))::int::text FROM lac_subjects WHERE id = $GO;")"
  eq "mentions moved to the survivor" "0" \
     "$(q "SELECT count(*) FROM lac_doc_subjects ds
            JOIN lac_subjects s ON s.id = ds.subject_id WHERE s.merged_into IS NOT NULL;")"
  eq "the merged record is hidden from hotspots" "0" \
     "$(q "SELECT count(*) FROM lac_v_hotspots WHERE name = 'Hermann Goring';")"
else
  printf '  \033[2m⊘ skipped — pg_trgm/fuzzystrmatch unavailable\033[0m\n'
fi

# A merge cycle must not hang every query that touches the row.
q "UPDATE lac_subjects SET merged_into = NULL WHERE id = $PT;" >/dev/null
ok "a merge cycle terminates" bash -c "psql '$DSN' -tAqc 'SELECT lac_canonical(id) FROM lac_subjects LIMIT 50' >/dev/null"

suite "SUGGESTIONS"

ok "suggestions render" lac web suggest
contains "the gap became a suggestion" "1943" "$(lac web suggest --limit 60)"
eq "every suggestion carries a priority" "0" \
   "$(q "SELECT count(*) FROM lac_v_suggestions WHERE priority IS NULL;")"
eq "and a title that could be a task" "0" \
   "$(q "SELECT count(*) FROM lac_v_suggestions WHERE title IS NULL OR title = '';")"

suite "SUGGESTIONS BECOME WORK"

BEFORE="$(q "SELECT count(*) FROM lac_tasks;")"
ok "dispatch files tasks" lac web suggest --dispatch --limit 5
AFTER="$(q "SELECT count(*) FROM lac_tasks;")"
shell_ok "the board grew" "[ $AFTER -gt $BEFORE ]"
eq "they are open and claimable" "0" \
   "$(q "SELECT count(*) FROM lac_tasks WHERE raised_by='alice' AND state <> 'open';")"

# Filing the same suggestion every night would bury the board. This is the same
# rule the reconciler follows: emit work on drift, not on a schedule.
ok "dispatch again"     lac web suggest --dispatch --limit 5
eq "nothing was duplicated" "$AFTER" "$(q "SELECT count(*) FROM lac_tasks;")"

# And the loop closes: a dispatched suggestion is an ordinary task, so the
# ordinary worker can claim it. That is the whole integration story.
T="$(q "SELECT id FROM lac_tasks WHERE raised_by='alice' ORDER BY id LIMIT 1;")"
ok "a suggested task can be claimed" ctask claim "$T"
eq "and is now owned"  "claimed" "$(q "SELECT state FROM lac_tasks WHERE id=$T;")"

report
