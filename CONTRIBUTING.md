# Contributing

## Before your first PR

Lacunari is AGPLv3, and commercial licences are offered alongside it. That only
works if one party can license the whole work, so contributions are covered by a
[CLA](CLA.md) — you keep the copyright to your code, and grant the right to
license it under other terms.

Signing is one line added to [CONTRIBUTORS.md](CONTRIBUTORS.md) in your first
pull request. Takes a minute, and it is checked before merge.

## Before a PR

```bash
tests/run-all.sh          # spins up a throwaway Postgres and tears it down
shellcheck --severity=warning $(find . -type f -not -path './.git/*' \
  -exec awk 'FNR==1 && /^#!.*bash/ {print FILENAME; nextfile}' {} +)
```

CI runs both against Postgres 14, 16 and 17. Both must be clean.

## House rules

**Never string-splice into SQL.** Use `sq`/`sq1`/`sqj` from `lib/lacdb.sh`
with `:'var'` placeholders. Every value in this system arrives from another
agent.

**One DB layer.** `lib/lacdb.sh` is the only place anything connects. If you
find yourself writing a `psql` invocation in a CLI, stop.

**Don't claim more than the code does.** The single worst bug in this project's
history was documentation: an orchestrator that said it spawned agents and
didn't. If a command's help text and its behaviour disagree, that is a bug of
the same severity as a crash.

**Portability matters and has bitten us repeatedly.** These are real bugs that
shipped:

- `flock` does not exist on macOS/BSD — the drainer silently did nothing.
- `sed -E`'s `\+` is a GNU extension — slugs kept their spaces.
- `IFS=$'\t'` collapses empty fields — every escalation for an unclaimed task
  parsed one field short.

Prefer `0x1f` separators, `mkdir` locks, and POSIX character classes.

**Apply migrations with `ON_ERROR_STOP=1`.** Without it, psql runs every
statement, reports nothing, and **exits 0** — so a migration whose transaction
aborted is indistinguishable from a clean install. That shipped once, and the
whole suite then ran against a schema silently missing an entire layer.

**`CREATE OR REPLACE VIEW` can only append columns.** Adding one in the middle
aborts the migration, which — see above — used to look like success.

**A boolean cast to `::text` is `true`/`false`**, not the `t`/`f` that psql
displays. Assertions comparing against `t` pass for the wrong reason.

`schema/` is applied in numeric order, and each file's header comment explains
why that layer exists. Read those before changing anything in it.

**Add a test with the fix.** Especially for anything that is supposed to *refuse*
something — use `deny()` in `tests/lib.sh`. A security control that stops working
usually keeps exiting 0.

## Adding things

- **A role**: drop `<name>.md` in `roles/` with the frontmatter the others use.
- **A policy**: drop `<name>.rules` in `rules/policies/`. Policies stack and the
  most restrictive verdict wins.
- **An executor**: any program honouring the contract in `tasks/lac-drain.sh` —
  task on stdin, exit 0 done / 2 refused / other blocked.
- **A UI**: build against the views in `schema/views.sql`, not the tables. See
  [docs/INTEGRATING.md](docs/INTEGRATING.md).

## Scope

Deliberately out of scope: an agent runtime. This coordinates agents; it does
not run them — `executors/` is the seam.

`ui/` is optional and stays that way. It is a browser client over PostgREST and
the `lac_v_*` views, so it holds no logic the CLI does not — if you find
yourself putting a rule in JavaScript, it belongs in a view or a policy. The
core still runs with no daemon. See [docs/ALTERNATIVES.md](docs/ALTERNATIVES.md) for what to use
instead when you need those.
