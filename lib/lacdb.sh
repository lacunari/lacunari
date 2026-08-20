#!/usr/bin/env bash
# lacdb.sh — the one place Lacunari talks to Postgres.
#
# Every CLI sources this. Fixing the connection, the quoting, or the error
# handling here fixes it everywhere — there is no per-CLI copy to drift.
#
# CONNECTION (in precedence order):
#   LAC_DSN='postgres://user:pw@host:5432/db'   explicit DSN — the default path
#   PGHOST/PGUSER/PGDATABASE/...                  standard libpq env vars
#   LAC_DB=mydb + LAC_SUDO=1                  local `sudo -u postgres` peer auth
#
# If nothing is set we fail loudly with instructions. We do NOT silently fall
# back to superuser peer auth: a tool that quietly connects as `postgres` is a
# tool that will one day quietly drop your table.
#
# SAFETY: pass values as parameters, never by string-splicing them into SQL.
#   sq   "SELECT * FROM t WHERE c = :'v'"  -v v="$USER_INPUT"
#   sq1  ... same, but returns a single bare value (-tAqX)
# psql's :'name' interpolation is literal-quoted and escape-safe, so a value
# containing a quote, a semicolon, or a dollar-quote tag cannot break out.
set -u

# --- resolve the connection once ---------------------------------------------
_lac_conn_kind() {
  if [ -n "${LAC_DSN:-}" ]; then echo dsn
  elif [ "${LAC_SUDO:-0}" = "1" ]; then echo sudo
  elif [ -n "${PGDATABASE:-}" ] || [ -n "${PGHOST:-}" ] || [ -n "${PGSERVICE:-}" ]; then echo env
  else echo none
  fi
}

lac_conn_describe() {
  case "$(_lac_conn_kind)" in
    dsn)  printf 'LAC_DSN (%s)\n' "$(printf '%s' "$LAC_DSN" | sed -E 's#(//[^:]*):[^@]*@#\1:***@#')" ;;
    sudo) printf 'sudo -u postgres, database %s (peer auth)\n' "${LAC_DB:-lac}" ;;
    env)  printf 'libpq env (PGDATABASE=%s PGHOST=%s PGUSER=%s)\n' "${PGDATABASE:-}" "${PGHOST:-local}" "${PGUSER:-$(whoami)}" ;;
    *)    printf 'NOT CONFIGURED\n' ;;
  esac
}

_lac_no_conn() {
  cat >&2 <<'EOF'
✗ Lacunari: no database configured.

  Set one of these and try again:

    export LAC_DSN='postgres://lac:pw@localhost:5432/lac'   # recommended
    export PGDATABASE=lac PGHOST=localhost PGUSER=lac         # libpq env vars
    export LAC_DB=lac LAC_SUDO=1                            # local peer auth (superuser)

  No database yet?  `docker compose up -d` in the repo root starts one and
  prints the DSN to export.
EOF
  return 3
}

# PSQL — raw runner. Prefer sq/sq1 below; use this only for -f, \copy, heredocs.
PSQL() {
  case "$(_lac_conn_kind)" in
    dsn)  psql "$LAC_DSN" -v ON_ERROR_STOP=1 "$@" ;;
    sudo) sudo -u postgres psql -d "${LAC_DB:-lac}" -v ON_ERROR_STOP=1 "$@" ;;
    env)  psql -v ON_ERROR_STOP=1 "$@" ;;
    *)    _lac_no_conn ;;
  esac
}

# sq — run SQL with safely-bound variables.
#   sq "SELECT id FROM t WHERE name = :'n'" -v n="$UNTRUSTED"
# Everything after the SQL string is passed through to psql (that is where -v goes).
sq() {
  local sql="$1"; shift
  printf '%s' "$sql" | PSQL "$@"
}

# sq1 — same, but quiet + tuples-only + unaligned: returns one bare value.
sq1() {
  local sql="$1"; shift
  printf '%s' "$sql" | PSQL -tAqX "$@"
}

# sqj — run a SELECT and emit a JSON array, for scripts and UIs.
#   sqj "SELECT id, title FROM lac_tasks WHERE lane_tag = :'l'" -v l=research
# Postgres builds the JSON, so types survive (numbers stay numbers, NULL stays
# null) and nothing has to be escaped on the way out.
sqj() {
  local sql="${1%;}"; shift
  printf 'SELECT COALESCE(json_agg(t), %s)::text FROM (%s) t;' "'[]'::json" "$sql" \
    | PSQL -tAqX "$@"
}

# lac_parse_flags — pulls --json out of the argument list.
#
# Sets LAC_JSON and rebuilds LAC_ARGS. Call it directly, never inside $( ):
# a command substitution runs in a subshell, so the variables it sets are
# discarded and --json silently does nothing.
#
#   lac_parse_flags "$@"
#   set -- ${LAC_ARGS[@]+"${LAC_ARGS[@]}"}
#
# (The ${a[@]+"${a[@]}"} form is needed because an empty array under `set -u` is
# an unbound-variable error on older bash.)
lac_parse_flags() {
  LAC_ARGS=()
  local a json=0
  for a in "$@"; do
    case "$a" in
      --json) json=1 ;;
      *)      LAC_ARGS+=("$a") ;;
    esac
  done
  # Exported rather than plainly assigned so it is unambiguously an output of
  # this function, and so shellcheck can see it is used outside this file.
  export LAC_JSON="$json"
}

# --- identity ----------------------------------------------------------------
# Every node picks one stable name. We refuse to invent one silently, because an
# unnamed peer makes the whole bus unreadable after the fact.
lac_need_name() {
  if [ -z "${LAC_NAME:-${CLAUDE_NAME:-}}" ]; then
    cat >&2 <<'EOF'
✗ Lacunari: no identity set.

  Pick one stable name for this node and export it:

    export LAC_NAME=ada-researcher

  (CLAUDE_NAME is also accepted, for compatibility with existing setups.)
EOF
    return 3
  fi
  LAC_NAME="${LAC_NAME:-$CLAUDE_NAME}"
  export LAC_NAME
}

# is_int — argument validation for anything that reaches SQL as a bare number.
lac_is_int() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }

# column_exists — for a migration that ALTERs an existing table rather than
# adding a new one (021_goal_kind.sql, 023_bus_findings.sql), to_regclass on a
# relation can't tell you the column landed. A CLI newer than the deployed
# schema surfaced as a raw "column does not exist" from Postgres instead of
# "apply migration N" — this is the check that lets a caller tell the
# difference before it ever reaches SQL.
lac_column_exists() {  # table column
  [ -n "$(sq1 "SELECT 1 FROM information_schema.columns
                WHERE table_name = :'t' AND column_name = :'c';" -v t="$1" -v c="$2" 2>/dev/null)" ]
}
