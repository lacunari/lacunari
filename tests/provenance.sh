#!/usr/bin/env bash
# tests/provenance.sh — results anyone can check.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_prov)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

# A small deterministic analysis, the shape a research group actually shares.
printf 'window,signal,noise\nA,4.2,0.3\nB,7.8,0.5\nC,2.1,0.9\n' > "$W/candidates.csv"
cat > "$W/score.py" <<'PYEOF'
#!/usr/bin/env python3
import csv
rows = list(csv.DictReader(open("candidates.csv")))
for w, s in sorted(((r["window"], float(r["signal"])/float(r["noise"])) for r in rows), key=lambda x: -x[1]):
    print("%s,%.4f" % (w, s))
PYEOF
chmod +x "$W/score.py"
( cd "$W" && ./score.py > scores.csv )
T1="$(q "INSERT INTO lac_tasks(title,lane_tag,raised_by) VALUES ('Score windows','research','alice') RETURNING id;")"

suite "ATTESTING"
ok "record a re-derivable result" lac attest "$T1" --output "$W/scores.csv" \
     --claim "signal-to-noise ranking" --method "cd $W && ./score.py" \
     --inputs "$W/candidates.csv,$W/score.py" --exact
A1="$(q "SELECT max(id) FROM lac_attestations;")"
H1="$(q "SELECT output_hash FROM lac_attestations WHERE id=$A1;")"
eq  "the hash is a sha256"        "64" "$(printf '%s' "$H1" | wc -c | tr -d ' ')"
eq  "the artefact was stored"     "1"  "$(q "SELECT count(*) FROM lac_artifacts WHERE hash='$H1';")"
eq  "inputs were hashed too"      "2"  "$(q "SELECT array_length(input_hashes,1) FROM lac_attestations WHERE id=$A1;")"
eq  "kind is exact"               "exact" "$(q "SELECT kind FROM lac_attestations WHERE id=$A1;")"
deny "--exact demands a method"   lac attest "$T1" --output "$W/scores.csv" --claim "x" --exact
deny "an empty output is refused" bash -c ": > '$W/empty'; lac attest $T1 --output '$W/empty' --claim x"
deny "an unknown task is refused" lac attest 99999 --output "$W/scores.csv" --claim x
# Same bytes, same hash: attesting twice adds a claim, not a duplicate artefact.
lac attest "$T1" --output "$W/scores.csv" --claim "same result, second look" >/dev/null
eq  "identical output reuses the artefact" "1" "$(q "SELECT count(*) FROM lac_artifacts WHERE hash='$H1';")"
eq  "but records another attestation"      "2" "$(q "SELECT count(*) FROM lac_attestations WHERE task_id=$T1;")"

suite "--run: attest and verify from one command"
ok "record by running the method directly" lac attest "$T1" --run "cd $W && ./score.py" --claim "via --run"
A2="$(q "SELECT max(id) FROM lac_attestations;")"
eq  "--run's hash matches the file-based attestation" "$H1" "$(q "SELECT output_hash FROM lac_attestations WHERE id=$A2;")"
eq  "--run stores the command as the method"      "cd $W && ./score.py" "$(q "SELECT method FROM lac_attestations WHERE id=$A2;")"
eq  "--run marks the attestation exact"           "exact" "$(q "SELECT kind FROM lac_attestations WHERE id=$A2;")"
LAC_NAME=dave lac verify "$A2" >/dev/null 2>&1
eq  "a peer reproduces a --run attestation"       "1" "$(q "SELECT count(*) FROM lac_verifications WHERE attestation_id=$A2 AND verdict='reproduced';")"
deny "--run and --method together are rejected"   lac attest "$T1" --run "true" --method "true" --claim x
deny "--run and --output together are rejected"   lac attest "$T1" --run "true" --output "$W/scores.csv" --claim x
deny "a failing --run command is refused"         lac attest "$T1" --run "exit 7" --claim x
eq  "the failed run left no new attestation"      "3" "$(q "SELECT count(*) FROM lac_attestations WHERE task_id=$T1;")"

suite "--validate: apply-and-check instead of re-derive"
printf 'diff --git a/x b/x\n+PATCHED\n' > "$W/fix.patch"
cat > "$W/apply_and_check.sh" <<'EOF'
#!/usr/bin/env bash
grep -q PATCHED "$LAC_ARTIFACT" && grep -q PATCHED
EOF
chmod +x "$W/apply_and_check.sh"
ok "record a patch as validated" lac attest "$T1" --output "$W/fix.patch" \
     --validate "$W/apply_and_check.sh" --claim "the getv-draw fix"
A3="$(q "SELECT max(id) FROM lac_attestations;")"
eq "kind is validated" "validated" "$(q "SELECT kind FROM lac_attestations WHERE id=$A3;")"
LAC_NAME=erin lac verify "$A3" >/dev/null 2>&1
eq "a peer validates it" "1" \
   "$(q "SELECT count(*) FROM lac_verifications WHERE attestation_id=$A3 AND verdict='reproduced';")"

# A patch whose own validator fails is DIFFERS, not a hash mismatch — there is
# no fresh output to hash-compare for a validated attestation.
printf 'not the marker' > "$W/bad.patch"
ok "record a bad patch as validated too" lac attest "$T1" --output "$W/bad.patch" \
     --validate "$W/apply_and_check.sh" --claim "a fix that does not apply"
A4="$(q "SELECT max(id) FROM lac_attestations;")"
LAC_NAME=erin lac verify "$A4" >/dev/null 2>&1
eq "a failing validator is recorded as differs" "1" \
   "$(q "SELECT count(*) FROM lac_verifications WHERE attestation_id=$A4 AND verdict='differs';")"
eq "and the attestation reads DISPUTED" "DISPUTED" "$(q "SELECT standing FROM lac_v_provenance WHERE id=$A4;")"

deny "--validate and --exact together are rejected" \
   lac attest "$T1" --output "$W/fix.patch" --validate "true" --exact --claim x
deny "--validate needs content" lac attest "$T1" --validate "true" --claim x

suite "BYTES COME BACK"
lac attest get "$H1" > "$W/roundtrip.csv"
shell_ok "the artefact round-trips byte-for-byte" "cmp -s '$W/scores.csv' '$W/roundtrip.csv'"

suite "VERIFYING"
LAC_NAME=bob   lac verify "$A1" >/dev/null 2>&1
LAC_NAME=carol lac verify "$A1" >/dev/null 2>&1
eq  "two peers reproduced it" "2" \
    "$(q "SELECT count(*) FROM lac_verifications WHERE attestation_id=$A1 AND verdict='reproduced';")"
eq  "which counts as confirmed" "confirmed" "$(q "SELECT standing FROM lac_v_provenance WHERE id=$A1;")"
eq  "and names the peers"       "2" "$(q "SELECT independent_confirmations FROM lac_v_provenance WHERE id=$A1;")"

# Change the inputs underneath and the re-derivation must disagree.
cp "$W/candidates.csv" "$W/candidates.bak"
printf 'window,signal,noise\nA,4.2,0.3\nB,9.9,0.5\nC,2.1,0.9\n' > "$W/candidates.csv"
LAC_NAME=dave lac verify "$A1" >/dev/null 2>&1
eq  "a different answer is recorded as differs" "1" \
    "$(q "SELECT count(*) FROM lac_verifications WHERE attestation_id=$A1 AND verdict='differs';")"
eq  "and the result is marked disputed" "DISPUTED" "$(q "SELECT standing FROM lac_v_provenance WHERE id=$A1;")"
cp "$W/candidates.bak" "$W/candidates.csv"

# Non-deterministic work is attested honestly and never faked as verified.
echo "B dominates on signal-to-noise." > "$W/summary.txt"
T2="$(q "INSERT INTO lac_tasks(title,lane_tag,raised_by) VALUES ('Summarise','research','alice') RETURNING id;")"
lac attest "$T2" --output "$W/summary.txt" --claim "prose summary" --inputs "$H1" >/dev/null
A2="$(q "SELECT max(id) FROM lac_attestations;")"
eq  "defaults to recorded" "recorded" "$(q "SELECT kind FROM lac_attestations WHERE id=$A2;")"
LAC_NAME=bob lac verify "$A2" >/dev/null 2>&1
eq  "recorded results verify as unverifiable" "unverifiable" \
    "$(q "SELECT verdict FROM lac_verifications WHERE attestation_id=$A2;")"
eq  "and are never counted as confirmed" "0" \
    "$(q "SELECT independent_confirmations FROM lac_v_provenance WHERE id=$A2;")"
contains "the standing says so" "recorded only" "$(q "SELECT standing FROM lac_v_provenance WHERE id=$A2;")"

# A method that will not run is unverifiable, not a failure of the claim.
T3="$(q "INSERT INTO lac_tasks(title,lane_tag,raised_by) VALUES ('Broken method','research','alice') RETURNING id;")"
lac attest "$T3" --output "$W/summary.txt" --claim "bad method" --method "exit 3" --exact >/dev/null
A3="$(q "SELECT max(id) FROM lac_attestations;")"
LAC_NAME=bob lac verify "$A3" >/dev/null 2>&1
eq  "a method that fails is unverifiable" "unverifiable" \
    "$(q "SELECT verdict FROM lac_verifications WHERE attestation_id=$A3;")"
eq  "not counted against the claim" "0" \
    "$(q "SELECT differs FROM lac_v_provenance WHERE id=$A3;")"

suite "LINEAGE AND IMMUTABILITY"
H2="$(q "SELECT output_hash FROM lac_attestations WHERE id=$A2;")"
contains "lineage reaches the upstream artefact" "${H1:0:12}" "$(lac attest lineage "$H2")"
deny "an attestation cannot be edited"  psql "$DSN" -qc "UPDATE lac_attestations SET claim='rewritten' WHERE id=$A1;"
deny "an attestation cannot be deleted" psql "$DSN" -qc "DELETE FROM lac_attestations WHERE id=$A1;"
eq  "the original claim is intact" "signal-to-noise ranking" "$(q "SELECT claim FROM lac_attestations WHERE id=$A1;")"

suite "SIGNING"
T4="$(q "INSERT INTO lac_tasks(title,lane_tag,raised_by) VALUES ('Signed','research','alice') RETURNING id;")"
LAC_ATTEST_KEY=labkey lac attest "$T4" --stdin --claim "a signed finding" <<< "finding: 42" >/dev/null
eq  "a signature is stored when a key is set" "t" \
    "$(q "SELECT (signature IS NOT NULL) FROM lac_attestations ORDER BY id DESC LIMIT 1;")"
eq  "and the view reports it"                 "t" \
    "$(q "SELECT signed FROM lac_v_provenance ORDER BY at DESC LIMIT 1;")"
lac attest "$T4" --stdin --claim "unsigned finding" <<< "finding: 43" >/dev/null
eq  "unsigned when no key is set" "f" \
    "$(q "SELECT (signature IS NOT NULL) FROM lac_attestations ORDER BY id DESC LIMIT 1;")"

report
