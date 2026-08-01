#!/usr/bin/env bash
# tests/federation.sh — two catalogues, neither surrendering authority.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

OURS="$(lac_test_db lac_test_fed_a)"  || { echo "✗ db a" >&2; exit 1; }
THEIRS="$(lac_test_db lac_test_fed_b)" || { echo "✗ db b" >&2; exit 1; }
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/a" "$W/b" "$W/files"
qa() { psql "$OURS"   -tAqc "$1"; }
qb() { psql "$THEIRS" -tAqc "$1"; }

cat > "$W/shared.txt" <<'EOF'
AFTER ACTION REPORT — 1st Airborne Division, Arnhem, September 1944.
EOF
printf 'Oosterbeek perimeter notes. The aid post recorded 240 wounded.\n' > "$W/a/perimeter.txt"
printf 'Signals log. Radio contact with divisional HQ lost on the second day.\n' > "$W/b/signals.txt"
printf 'XXX Corps logistics appendix, fuel state 19 September.\n' > "$W/b/logistics.txt"
cp "$W/shared.txt" "$W/a/aar.txt"
cp "$W/shared.txt" "$W/b/after-action-report.txt"

# Build each club's library independently.
LAC_DSN="$OURS"   LAC_NAME=alice lac doc add "$W/a"/*.txt --source alice >/dev/null
LAC_DSN="$OURS"   LAC_NAME=alice lac doc extract >/dev/null
LAC_DSN="$THEIRS" LAC_NAME=kew   lac doc add "$W/b"/*.txt --source kew-archive >/dev/null
LAC_DSN="$THEIRS" LAC_NAME=kew   lac doc extract >/dev/null
for f in "$W/b"/*.txt; do
  H="$( (command -v sha256sum >/dev/null && sha256sum "$f" || shasum -a 256 "$f") | awk '{print $1}')"
  cp "$f" "$W/files/$H"
done

suite "PUBLISHING A CATALOGUE"
LAC_DSN="$THEIRS" LAC_NAME=kew LAC_CATALOGUE_NAME=kew LAC_FETCH_BASE="file://$W/files" \
  lac peer export --with-text > "$W/cat.json"
shell_ok "the catalogue is valid JSON" "python3 -c 'import json,sys; json.load(open(sys.argv[1]))' '$W/cat.json'"
eq "it lists every document" "3" \
   "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["documents"]))' "$W/cat.json")"
shell_ok "it carries hashes, not archives" \
  "python3 -c \"
import json,sys
d=json.load(open('$W/cat.json'))
assert all(len(x['hash'])==64 for x in d['documents'])
assert all('content' not in x for x in d['documents'])\""
shell_ok "text is included when asked for" \
  "python3 -c \"
import json
d=json.load(open('$W/cat.json'))
assert any(x.get('body') for x in d['documents'])\""
LAC_DSN="$THEIRS" LAC_NAME=kew lac peer export > "$W/cat-notext.json"
shell_ok "and omitted when not" \
  "python3 -c \"
import json
d=json.load(open('$W/cat-notext.json'))
assert not any(x.get('body') for x in d['documents'])\""

suite "PULLING A PEER"
export LAC_DSN="$OURS" LAC_NAME=alice
ok       "register the peer"  lac peer add kew "file://$W/cat.json"
deny     "a peer needs a url" lac peer add lonely
ok       "pull the catalogue" lac peer pull kew
eq  "we know of their documents" "3" "$(qa "SELECT count(*) FROM lac_peer_docs;")"
eq  "without holding the bytes"  "2" "$(qa "SELECT count(*) FROM lac_docs;")"
eq  "overlap is detected"        "1" "$(qa "SELECT overlap FROM lac_v_federation WHERE peer='kew';")"
eq  "and what is new to us"      "2" "$(qa "SELECT new_to_us FROM lac_v_federation WHERE peer='kew';")"
eq  "and what only we hold"      "1" "$(qa "SELECT we_hold_they_do_not FROM lac_v_federation WHERE peer='kew';")"
ok  "pulling twice is harmless"  lac peer pull kew
eq  "still three known"          "3" "$(qa "SELECT count(*) FROM lac_peer_docs;")"
eq  "the sync is logged"         "2" "$(qa "SELECT count(*) FROM lac_peer_syncs;")"
deny "an unknown peer is refused" lac peer pull nobody
deny "a missing catalogue fails"  bash -c "lac peer add ghost file:///nope.json >/dev/null && lac peer pull ghost"

suite "A PEER IS EVIDENCE, NOT AUTHORITY"
# Same bytes, different titles. Ours must be untouched.
eq  "our title is unchanged" "aar.txt" \
    "$(qa "SELECT title FROM lac_docs WHERE hash IN (SELECT hash FROM lac_peer_docs) LIMIT 1;")"
eq  "theirs is recorded as theirs" "after-action-report.txt" \
    "$(qa "SELECT title FROM lac_peer_docs WHERE hash IN (SELECT hash FROM lac_docs);")"
eq  "the disagreement is counted" "1" "$(qa "SELECT title_conflicts FROM lac_v_federation WHERE peer='kew';")"
contains "and shown side by side" "after-action-report" "$(lac peer diff kew --conflicts)"
contains "theirs-only is listed"  "signals.txt"   "$(lac peer diff kew --theirs)"
contains "ours-only is listed"    "perimeter.txt" "$(lac peer diff kew --ours)"
not_contains "ours-only excludes the shared doc" "aar.txt" "$(lac peer diff kew --ours)"

suite "SEARCH ACROSS CATALOGUES"
FED="$(lac peer search 'radio contact')"
contains "finds a document only they hold" "signals.txt" "$FED"
contains "and says we do not have it"      "no"          "$FED"
MINE="$(lac peer search 'wounded aid post')"
contains "finds our own too" "perimeter.txt" "$MINE"
contains "marked as held"    "yes"           "$MINE"

suite "FETCHING, VERIFIED"
SIG="$(qa "SELECT hash FROM lac_peer_docs WHERE title='signals.txt';")"
ok  "fetch a document we found" lac peer fetch kew "${SIG:0:12}"
eq  "it is now in our library"  "1" "$(qa "SELECT count(*) FROM lac_docs WHERE hash='$SIG';")"
eq  "attributed to the peer"    "kew" \
    "$(qa "SELECT s.name FROM lac_contributions c JOIN lac_sources s ON s.id=c.source_id WHERE c.doc_hash='$SIG';")"
contains "fetching it again is a no-op" "already hold" "$(lac peer fetch kew "${SIG:0:12}")"

# A peer that serves bytes not matching the hash it published must be refused.
LOG="$(qa "SELECT hash FROM lac_peer_docs WHERE title='logistics.txt';")"
echo "these are not the bytes that were promised" > "$W/files/$LOG"
deny "tampered bytes are rejected" lac peer fetch kew "${LOG:0:12}"
eq  "and nothing is stored"       "0" "$(qa "SELECT count(*) FROM lac_docs WHERE hash='$LOG';")"
contains "the mismatch is explained" "do not match the hash" \
    "$(lac peer fetch kew "${LOG:0:12}" 2>&1 || true)"

suite "OVERVIEW"
contains "the federation view lists the peer" "kew" "$(lac peer list)"

report
