#!/usr/bin/env bash
# tests/run-all.sh — run every suite.
#
#   tests/run-all.sh                 start a throwaway Postgres, run everything
#   LAC_TEST_DSN=… tests/run-all.sh    use an existing one (CI does this)
#   tests/run-all.sh core            run one suite
#
# With no LAC_TEST_DSN this provisions a temporary cluster with initdb and
# tears it down on exit, so a contributor needs Postgres installed but does not
# need one running, and nothing they already have is touched.
set -u
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do L="$(readlink "$SELF")"; case "$L" in /*) SELF="$L";; *) SELF="$(dirname "$SELF")/$L";; esac; done
REPO="$(cd "$(dirname "$SELF")/.." && pwd)"
export REPO

WANT="${1:-}"
TMPCLUSTER=""

cleanup() {
  if [ -n "$TMPCLUSTER" ]; then
    pg_ctl -D "$TMPCLUSTER/data" stop -m immediate >/dev/null 2>&1
    rm -rf "$TMPCLUSTER"
  fi
}
trap cleanup EXIT

# repo.sh is static-only; run it first and skip provisioning if that is all we want.
if [ "$WANT" = "repo" ]; then
  exec bash "$REPO/tests/repo.sh"
fi

if [ -z "${LAC_TEST_DSN:-}" ]; then
  command -v initdb >/dev/null 2>&1 || {
    echo "✗ no LAC_TEST_DSN and initdb is not on PATH." >&2
    echo "  Either install Postgres, or point at a test database:" >&2
    echo "    LAC_TEST_DSN='postgres://user:pw@host:5432/postgres' tests/run-all.sh" >&2
    exit 3; }

  # Short path: the unix socket directory has a ~103 byte limit, and the usual
  # temp dirs on macOS blow straight through it.
  TMPCLUSTER="$(mktemp -d /tmp/osw-test.XXXXXX)"
  # A fixed port makes two concurrent runs (CI matrix, a stray background run)
  # fight over the same cluster and fail with a confusing "cannot create
  # database". Pick a free one instead.
  PORT="${LAC_TEST_PORT:-}"
  if [ -z "$PORT" ]; then
    PORT=55990
    while [ "$PORT" -lt 56090 ]; do
      (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null && { exec 3<&- 3>&-; PORT=$((PORT+1)); continue; }
      break
    done
  fi
  echo "postgres" > "$TMPCLUSTER/pw"
  echo "▸ starting a throwaway Postgres on port $PORT"
  initdb -D "$TMPCLUSTER/data" -U postgres --auth=scram-sha-256 \
         --pwfile="$TMPCLUSTER/pw" --encoding=UTF8 --locale=C >/dev/null 2>&1 || {
    echo "✗ initdb failed" >&2; exit 1; }
  pg_ctl -D "$TMPCLUSTER/data" -l "$TMPCLUSTER/log" \
         -o "-p $PORT -k $TMPCLUSTER -c listen_addresses=localhost" start >/dev/null 2>&1
  for _ in $(seq 1 20); do
    psql "postgres://postgres:postgres@localhost:$PORT/postgres" -tAqc 'SELECT 1' >/dev/null 2>&1 && break
    sleep 0.5
  done
  export LAC_TEST_DSN="postgres://postgres:postgres@localhost:$PORT/postgres"
fi

psql "$LAC_TEST_DSN" -tAqc 'SELECT 1' >/dev/null 2>&1 || {
  echo "✗ cannot reach LAC_TEST_DSN" >&2; exit 1; }

printf '▸ postgres %s\n' "$(psql "$LAC_TEST_DSN" -tAqc 'SHOW server_version;')"

rc=0
for suite in repo idempotence core fleet scale reconcile integrate provenance library federation facets web goals code withdraw lines locks speckit executor forks changes merge team-mode; do
  [ -n "$WANT" ] && [ "$WANT" != "$suite" ] && continue
  [ -f "$REPO/tests/$suite.sh" ] || continue
  bash "$REPO/tests/$suite.sh" || rc=1
done
exit $rc
