#!/usr/bin/env bash
# tests/code.sh — a codebase has its own shape of missing.
#
# The corpus below is a tiny repository with, on purpose: a module nothing
# documents, a file nothing names, a symbol nothing uses, and a file no test
# mentions. Those are the code equivalents of a hole in 1943.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

DSN="$(lac_test_db lac_test_code)" || { echo "✗ could not create the test database" >&2; exit 1; }
export LAC_DSN="$DSN" LAC_NAME="alice"
export PATH="$REPO/bin:$REPO/tasks:$PATH"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
q() { psql "$DSN" -tAqc "$1"; }

mkdir -p "$W/repo"
cat > "$W/repo/engine.py" <<'EOF'
import hashlib

def claim_task(task_id):
    return task_id

def compute_digest(payload):
    return hashlib.sha256(payload).hexdigest()
EOF
cat > "$W/repo/orphan_module.py" <<'EOF'
def never_called_anywhere(x):
    return x * 2
EOF
cat > "$W/repo/test_engine.py" <<'EOF'
from engine import claim_task

def test_claim():
    assert claim_task(1) == 1
EOF
cat > "$W/repo/README.md" <<'EOF'
# The project

engine.py holds the claim logic. See test_engine.py for coverage.
EOF

suite "A CODE CORPUS"

ok "index the repo"  lac doc add "$W/repo/engine.py" "$W/repo/orphan_module.py" \
                                   "$W/repo/test_engine.py" "$W/repo/README.md" --source repo
ok "extract"         lac doc extract

eq "code files were recognised" "3" \
   "$(q "SELECT count(*) FROM lac_v_code_files WHERE file LIKE '%.py';")"
# A README is prose, not a module: it must not be counted as code to document.
eq "the language is right" "python" \
   "$(q "SELECT language FROM lac_v_code_files WHERE file='engine.py';")"
eq "symbols were counted" "1" \
   "$(q "SELECT (symbols >= 2)::int::text FROM lac_v_code_files WHERE file='engine.py';")"

suite "WHO NAMES WHOM"

# engine.py is named by both README.md and test_engine.py.
eq "a named file knows it"   "1" \
   "$(q "SELECT (named_by >= 2)::int::text FROM lac_v_code_files WHERE file='engine.py';")"
# orphan_module.py is named by nothing at all.
eq "an orphan file knows it" "0" \
   "$(q "SELECT named_by FROM lac_v_code_files WHERE file='orphan_module.py';")"

suite "SYMBOLS NOTHING USES"

# claim_task is defined in engine.py and used in test_engine.py.
eq "a used symbol is not an orphan" "1" \
   "$(q "SELECT (referenced_in >= 1)::int::text FROM lac_v_orphan_symbols
          WHERE symbol='claim_task' AND file='engine.py';")"
# never_called_anywhere appears in exactly one file.
eq "an unused symbol is found" "0" \
   "$(q "SELECT referenced_in FROM lac_v_orphan_symbols
          WHERE symbol='never_called_anywhere';")"
# Short names match everywhere and tell you nothing, so they are excluded.
eq "very short symbols are not reported" "0" \
   "$(q "SELECT count(*) FROM lac_v_orphan_symbols WHERE length(symbol) < 4;")"

suite "THE CODE GAPS"

eq "the orphan file is counted"    "1" "$(q "SELECT files_nothing_names FROM lac_v_code_gaps;")"
eq "the unused symbol is counted"  "1" \
   "$(q "SELECT (symbols_nothing_uses >= 1)::int::text FROM lac_v_code_gaps;")"
eq "undocumented files are counted" "1" \
   "$(q "SELECT (files_no_doc_mentions >= 1)::int::text FROM lac_v_code_gaps;")"
eq "the documented one is not"      "0" \
   "$(q "SELECT count(*) FROM lac_v_code_suggestions
          WHERE kind='undocumented' AND about='engine.py';")"
eq "the tested one is not flagged"  "0" \
   "$(q "SELECT count(*) FROM lac_v_code_suggestions
          WHERE kind='untested' AND about='engine.py';")"
contains "gaps renders the code section" "files_nothing_names" "$(lac web gaps)"

suite "CODE SUGGESTIONS ARE TASK-SHAPED"

contains "an undocumented module is proposed" "orphan_module.py" \
   "$(q "SELECT string_agg(title,' | ') FROM lac_v_code_suggestions WHERE kind='undocumented';")"
contains "an unused symbol is proposed" "never_called_anywhere" \
   "$(q "SELECT string_agg(title,' | ') FROM lac_v_code_suggestions WHERE kind='unused_symbol';")"
eq "every one carries a priority" "0" \
   "$(q "SELECT count(*) FROM lac_v_code_suggestions WHERE priority IS NULL;")"
eq "and a usable title"           "0" \
   "$(q "SELECT count(*) FROM lac_v_code_suggestions WHERE title IS NULL OR title='';")"

suite "THE TWO CORPORA DO NOT CONTAMINATE EACH OTHER"

# The bug this whole layer exists to fix: a codebase was being told to
# "Corroborate Model Tier from a second source".
eq "a code corpus is never told to corroborate" "0" \
   "$(q "SELECT count(*) FROM lac_v_all_suggestions WHERE kind='single_source';")"
contains "but it IS told what to document" "orphan_module.py" \
   "$(q "SELECT string_agg(title,' | ') FROM lac_v_all_suggestions WHERE kind='undocumented';")"
ok "suggest renders the union" lac web suggest

suite "THE CODEBASE PLANNER"

ok "a code goal" lac goal add "Understand this repository" --criteria "every module documented" --depth 2
G="$(q "SELECT id FROM lac_goals WHERE title='Understand this repository';")"
R="$(q "SELECT root_task_id FROM lac_goals WHERE id=$G;")"

# The context pack must carry the code slice, or the planner is blind to it.
CTX="$(lac goal context "$R")"
contains "the context carries code stats"       "files_nothing_names" "$CTX"
contains "and the code suggestions"             "orphan_module.py"    "$CTX"

ok "plan with the codebase planner" lac goal plan "$G" --planner "$REPO/planners/codebase"
eq "it filed work" "1" \
   "$(q "SELECT (count(*) > 0)::int::text FROM lac_tasks WHERE goal_id=$G AND parent_id IS NOT NULL;")"
PLANNED="$(q "SELECT string_agg(title, ' | ') FROM lac_tasks WHERE goal_id=$G AND parent_id IS NOT NULL;")"
contains "grounded in a real file" "orphan_module.py" "$PLANNED"
not_contains "and never proposes corroboration" "Corroborate" "$PLANNED"

# An empty corpus must produce "go and index something", not invented structure.
D2="$(lac_test_db lac_test_code_empty)" || exit 1
LAC_DSN="$D2" lac goal add "Empty repo" --criteria "x" --depth 2 >/dev/null
G2="$(psql "$D2" -tAqc "SELECT id FROM lac_goals WHERE title='Empty repo';")"
LAC_DSN="$D2" lac goal plan "$G2" --planner "$REPO/planners/codebase" >/dev/null 2>&1
contains "an empty corpus is told to index first" "Index the codebase" \
   "$(psql "$D2" -tAqc "SELECT string_agg(title,' | ') FROM lac_tasks WHERE goal_id=$G2 AND parent_id IS NOT NULL;")"

report
