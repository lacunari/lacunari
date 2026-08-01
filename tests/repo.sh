#!/usr/bin/env bash
# tests/repo.sh — static checks that need no database.
#
# These exist because of things that actually broke: a CI workflow that failed to
# parse (so zero jobs ran and the failure said nothing), and CLIs shipped without
# an executable bit. Cheap to check, annoying to debug later.
set -u
REPO="${REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$REPO/tests/lib.sh"

cd "$REPO" || exit 1

suite "REPO HYGIENE"

# YAML that GitHub or Docker has to parse. A syntax error here shows up as a
# zero-job run with no log, which is the worst possible feedback.
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null; then
  for f in .github/workflows/*.yml docker-compose.yml; do
    [ -f "$f" ] || continue
    ok "$f parses as YAML" python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" "$f"
  done
  ok "workflow declares jobs" python3 -c "
import yaml
d = yaml.safe_load(open('.github/workflows/ci.yml'))
assert d.get('jobs'), 'no jobs defined'
for name, job in d['jobs'].items():
    assert job.get('steps'), f'job {name} has no steps'
"
else
  _pass "YAML checks skipped (no pyyaml)"
fi

# Every SQL file should at least be readable and non-empty; a truncated schema
# fails in a confusing way at install time.
for f in schema/*.sql; do
  shell_ok "$f is non-empty" "[ -s '$f' ]"
done

# The installer symlinks these; a missing executable bit makes them fail with a
# permission error that looks like a PATH problem.
for c in bin/lac bin/cboard bin/crole bin/lac-admin bus/csend bus/cread bus/cwho \
         bus/cwatch tasks/ctask identity/cagent identity/cperm rules/crule \
         orchestrator/cbuild pods/cpod observability/cstatus observability/cask \
         observability/cresolve executors/shell executors/claude-code \
         tasks/lac-keeper.sh tasks/lac-drain.sh install.sh quickstart.sh \
         bin/lac-work bin/lac-spend bin/lac-digest bin/lac-replay \
         demo/crash-recovery.sh bin/lac-reconcile bin/lac-ingest bin/lac-hook \
         bin/lac-attest bin/lac-verify bin/lac-doc bin/lac-peer extractors/auto \
         connectors/github-issues connectors/slack-notify \
         observers/tls-expiry observers/http-health observers/git-freshness observers/disk-space; do
  shell_ok "$c is executable" "[ -x '$c' ]"
done

# Every CLI the installer links must actually exist under that path.
INSTALLED="$(sed -n '/^CLIS=(/,/^)/p' install.sh | grep -oE '[a-z]+/[a-z-]+' || true)"
for c in $INSTALLED; do
  shell_ok "install.sh references a real file: $c" "[ -f '$c' ]"
done

# Docs shouldn't point at files that don't exist. Links resolve relative to the
# file they appear in, not to the repo root — getting that wrong is how a link
# checker reports false failures and then gets ignored.
MISSING=0
for doc in README.md CONTRIBUTING.md SECURITY.md docs/*.md mcp/README.md; do
  [ -f "$doc" ] || continue
  dir="$(dirname "$doc")"
  while IFS= read -r link; do
    # Anything with a URI scheme is not ours to resolve. Matching only "http*"
    # meant the first mailto: link in the README failed as a missing file.
    case "$link" in *://*|mailto:*|tel:*|"#"*|"") continue ;; esac
    target="${link%%#*}"
    [ -z "$target" ] && continue
    if [ ! -e "$dir/$target" ]; then
      echo "      $doc → $target"
      MISSING=$((MISSING+1))
    fi
  done < <(grep -ohE '\]\([^)]+\)' "$doc" 2>/dev/null | sed -E 's/^\]\(//; s/\)$//')
done
eq "no broken relative doc links" "0" "$MISSING"


report
