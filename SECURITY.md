# Security

## Reporting

Email **hello@lacunari.com** with "Lacunari" in the subject. Please don't open a
public issue for anything exploitable.

## The threat model, stated plainly

**By default, Lacunari is not a security boundary.** One shared credential,
identity from an environment variable, and `cperm`/`crule` as cooperative gates
that only constrain agents which choose to call them. That is appropriate when
every peer is you.

**For more than one person, turn on [team mode](docs/TEAM.md).** Then:

| | Default | Team mode |
|---|---|---|
| Identity | self-asserted via `LAC_NAME` | the connected Postgres role, server-stamped |
| Lane permissions | advisory | row-level security |
| Audit | none | append-only, no member can rewrite it |
| Removing someone | rotate one shared password for everyone | `lac-admin revoke` |

`tests/team-mode.sh` verifies these controls against a live database. Run it
after any change to `schema/team-mode.sql`.

## Known limits, even in team mode

- **Members can read everything.** The boundary is on writes. If one group must
  not read another's work, run separate databases.
- **Operators are trusted.** Anyone in `lac_admin` can act on any lane and any
  row. Grant it to the keeper, the drainer, and as few humans as possible.
- **A DSN is a credential.** Anyone holding one *is* that member. Distribute
  privately and rotate with `revoke` then `restore`.
- **`executors/shell` runs arbitrary commands from the database** with the
  drainer's privileges. Only use it where every peer that can write to
  `lac_tasks` is already trusted to run commands on that machine.
- **Use TLS.** The bundled `team` compose profile rejects non-TLS connections;
  a hand-rolled deployment must do the same, or every password and task body
  crosses the network in clear text.

## Practices

- All SQL is parameterised; `tests/core.sh` includes injection attempts through
  channels, message bodies, titles, lanes and agent names.
- `schema/grants.sql` deliberately withholds `DELETE`, `TRUNCATE`, `CREATE` and
  `DROP` from member roles.
- Secrets never belong in a task title, detail, or bus message — they are stored
  in plain text and visible to every member.
