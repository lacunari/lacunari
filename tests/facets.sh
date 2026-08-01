#!/usr/bin/env bash
# tests/facets.sh — deep metadata: typed facets, code as material, geography,
# and the gaps. Nothing here needs exiftool or Pillow; the EXIF path is exercised
# only when an extractor is actually present, so CI proves the schema and the
# code extractor on every runner and the photo path wherever it can.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_facets)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

suite "TYPED FACETS"

# A facet keeps its value three ways. Getting this wrong is what makes range
# queries either impossible or fatal, so it is asserted directly.
mkdir -p "$W/src"
cat > "$W/src/engine.py" <<'EOF'
import os
import hashlib
from collections import defaultdict

def claim_task(task_id):
    return task_id

class Engine:
    def run(self):
        return claim_task(1)
EOF
cat > "$W/src/queue.sql" <<'EOF'
CREATE TABLE lac_widgets (id int);
CREATE OR REPLACE FUNCTION lac_claimable() RETURNS int AS $$ SELECT 1 $$ LANGUAGE sql;
EOF
ok "catalogue a small source tree" lac doc add "$W/src/engine.py" "$W/src/queue.sql" --source alice
ok "extract"                       lac doc extract

PY_HASH="$(q "SELECT hash FROM lac_docs WHERE title='engine.py';")"
eq "the python file was recognised" "python" \
   "$(q "SELECT value FROM lac_doc_facets WHERE doc_hash='$PY_HASH' AND key='code.language';")"

# The bug that made 19 files come out 'unknown': the extractor read the language
# from the mktemp copy, which has no extension.
eq "language survives the temp-file copy" "0" \
   "$(q "SELECT count(*) FROM lac_doc_facets WHERE key='code.language' AND value='unknown';")"

eq "line count is stored as a number" "1" \
   "$(q "SELECT count(*) FROM lac_doc_facets
          WHERE doc_hash='$PY_HASH' AND key='code.lines' AND value_num IS NOT NULL;")"
contains "symbols were found" "claim_task" \
   "$(q "SELECT string_agg(value,',' ORDER BY value) FROM lac_doc_facets
          WHERE doc_hash='$PY_HASH' AND key='code.symbol';")"
contains "imports were found" "hashlib" \
   "$(q "SELECT string_agg(value,',' ORDER BY value) FROM lac_doc_facets
          WHERE doc_hash='$PY_HASH' AND key='code.import';")"

# A file legitimately carries many values for one key.
shell_ok "many values may share one key" \
  "[ \"\$(psql '$DSN' -tAqc \"SELECT count(*) FROM lac_doc_facets WHERE doc_hash='$PY_HASH' AND key='code.symbol';\")\" -ge 2 ]"

suite "THE TYPING TRIGGER"

# Parse on write, and only when it looks like a date — otherwise every integer
# facet becomes a spurious point in time.
q "INSERT INTO lac_doc_facets(doc_hash,key,value) VALUES
     ('$PY_HASH','test.num','42'),
     ('$PY_HASH','test.date','1944:09:19 14:30:00'),
     ('$PY_HASH','test.text','Arnhem'),
     ('$PY_HASH','test.notanum','12abc');" >/dev/null

eq "a number parses as numeric"  "42"   "$(q "SELECT value_num::int FROM lac_doc_facets WHERE key='test.num';")"
eq "a number is NOT a timestamp" ""     "$(q "SELECT COALESCE(value_ts::text,'') FROM lac_doc_facets WHERE key='test.num';")"
eq "an EXIF date parses"         "1944-09-19" \
   "$(q "SELECT to_char(value_ts,'YYYY-MM-DD') FROM lac_doc_facets WHERE key='test.date';")"
eq "text stays text"             ""     "$(q "SELECT COALESCE(value_num::text,'') FROM lac_doc_facets WHERE key='test.text';")"
# An unparseable value must not raise — one bad row cannot poison a scan.
eq "a malformed number is tolerated" ""  "$(q "SELECT COALESCE(value_num::text,'') FROM lac_doc_facets WHERE key='test.notanum';")"
q "DELETE FROM lac_doc_facets WHERE key LIKE 'test.%';" >/dev/null

suite "CODE AS MATERIAL"

contains "a SQL symbol is located"  "queue.sql"  "$(lac doc symbol lac_claimable)"
contains "a python symbol is located" "engine.py" "$(lac doc symbol claim_task)"
eq "the view knows both languages" "2" \
   "$(q "SELECT count(DISTINCT language) FROM lac_v_symbols WHERE language IS NOT NULL;")"
contains "a range query works" "engine.py" "$(lac doc find code.lines ">" 3)"
not_contains "and excludes what is under it" "engine.py" "$(lac doc find code.lines ">" 100000)"
contains "an exact query works" "engine.py" "$(lac doc find code.language=python)"
ok "the facet summary renders" lac doc facets

suite "GEOGRAPHY"

# Proven without EXIF so it runs everywhere: lac_v_geo and lac_km are the
# things under test, not Pillow.
SQL_HASH="$(q "SELECT hash FROM lac_docs WHERE title='queue.sql';")"
q "INSERT INTO lac_doc_facets(doc_hash,key,value) VALUES
     ('$PY_HASH','exif.gps_lat','51.9797'), ('$PY_HASH','exif.gps_lon','5.9110'),
     ('$SQL_HASH','exif.gps_lat','52.0000'), ('$SQL_HASH','exif.gps_lon','5.8700');" >/dev/null

eq "both are placed"  "2" "$(q "SELECT count(*) FROM lac_v_geo;")"
# Arnhem bridge to the Oosterbeek perimeter is a little over 3 km.
eq "the distance is right to the kilometre" "3" \
   "$(q "SELECT trunc(lac_km(51.9797,5.9110,52.0000,5.8700))::int;")"
eq "zero distance to itself" "0.00" "$(q "SELECT lac_km(51.9797,5.9110,51.9797,5.9110);")"
# LEAST/GREATEST clamp: without it acos() raises on identical points on some
# platforms, which turns a search into an error.
ok "an antipodal pair does not raise" bash -c "psql '$DSN' -tAqc 'SELECT lac_km(90,0,-90,0);' >/dev/null"

eq "a 5 km radius finds both"   "2" "$(q "SELECT count(*) FROM lac_v_geo WHERE lac_km(51.9797,5.9110,lat,lon) <= 5;")"
eq "a 1 km radius finds one"    "1" "$(q "SELECT count(*) FROM lac_v_geo WHERE lac_km(51.9797,5.9110,lat,lon) <= 1;")"
contains "near reports a distance" "engine.py" "$(lac doc near 51.9797 5.9110 5)"

suite "THE GAPS"

ok "gaps renders" lac doc gaps
# Every document here has facets, so nothing should be reported as bare.
eq "nothing is without metadata" "0" "$(q "SELECT no_metadata FROM lac_v_gaps;")"
q "INSERT INTO lac_docs(hash,title,media_type,size_bytes,uri)
   VALUES (repeat('a',64),'orphan.bin','application/octet-stream',1,'file:///orphan.bin')
   ON CONFLICT DO NOTHING;" >/dev/null
eq "a bare document is counted"  "1" "$(q "SELECT no_metadata FROM lac_v_gaps;")"

suite "PHOTOGRAPHS"

# Only if this machine can actually read EXIF. A runner without exiftool or
# Pillow must not fail the suite — but it must not silently pretend to pass
# either, so the skip is printed.
PHOTO="$W/photo.jpg"
MADE=0
if command -v python3 >/dev/null 2>&1; then
  for PRE in "" "arch -arm64" "arch -x86_64"; do
    # shellcheck disable=SC2086
    if $PRE python3 - "$PHOTO" <<'PY' >/dev/null 2>&1
import sys
from PIL import Image
from PIL.ExifTags import Base
def dms(d):
    a=abs(d); deg=int(a); m=int((a-deg)*60); s=round((a-deg-m/60)*3600,4)
    return (float(deg), float(m), float(s))
img = Image.new("RGB",(640,480),(90,90,90))
ex = Image.Exif()
ex[Base.Make.value] = "Leica"
ex[Base.Model.value] = "IIIc"
ex[Base.ImageDescription.value] = "Bridge at Arnhem from the north ramp"
ex[Base.DateTimeOriginal.value] = "1944:09:19 14:30:00"
ex[34853] = {1:"N", 2:dms(51.9797), 3:"E", 4:dms(5.9110), 6:12.0}
img.save(sys.argv[1], exif=ex)
PY
    then MADE=1; break; fi
  done
fi

if [ "$MADE" = 1 ]; then
  ok "catalogue a photograph"  lac doc add "$PHOTO" --source alice --title "Arnhem bridge"
  ok "extract its EXIF"        lac doc extract
  PH="$(q "SELECT hash FROM lac_docs WHERE title='Arnhem bridge';")"
  f() { q "SELECT value FROM lac_doc_facets WHERE doc_hash='$PH' AND key='$1';"; }
  eq "the camera is known"     "Leica" "$(f exif.camera_make)"
  eq "the model is known"      "IIIc"  "$(f exif.camera_model)"
  eq "the date is typed"       "1944-09-19" \
     "$(q "SELECT to_char(value_ts,'YYYY-MM-DD') FROM lac_doc_facets
            WHERE doc_hash='$PH' AND key='exif.taken_at';")"
  # The half that never worked: the Pillow path emitted no GPS at all, so a
  # photograph could not be found by where it was taken.
  eq "latitude survives as decimal degrees" "51.9797" "$(f exif.gps_lat)"
  eq "longitude survives"                   "5.911"   "$(f exif.gps_lon)"
  eq "the photograph is on the map"         "1" \
     "$(q "SELECT count(*) FROM lac_v_geo WHERE hash='$PH';")"
  # A human-written caption is text, and must be searchable as text.
  contains "the caption is searchable" "Arnhem bridge" "$(lac doc search 'north ramp')"
else
  printf '  \033[2m⊘ skipped — no exiftool and no python3 with Pillow\033[0m\n'
fi

report
