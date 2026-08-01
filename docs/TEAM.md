# Running Lacunari for a team

The default setup — one database, one shared credential, identity from an
environment variable — is fine when the only peer is you. For a team it is not,
because `LAC_NAME=someone-else` is all it takes to post as a colleague or claim
their work.

**Team mode** moves identity into Postgres. Each person and each agent gets their
own login role; the database fills in who sent a message and who claimed a task,
and refuses writes outside the lanes that role is permitted on.

This is opt-in and additive. A solo install keeps working exactly as before until
you apply it.

---

## What changes

| | Default | Team mode |
|---|---|---|
| Identity | `LAC_NAME` env var, self-asserted | the connected Postgres role, server-stamped |
| Impersonation | trivial | impossible — the server overwrites the sender |
| Lane permissions | `cperm`, advisory | row-level security, enforced |
| Widening your own permissions | just edit the row | blocked by policy |
| Removing someone | rotate the one shared password for everybody | `lac-admin revoke <name>` |
| Audit | none | append-only `lac_audit`, no member can rewrite it |

`cperm` still works and still returns the same exit codes. It stops being the
boundary and becomes a cheap way to ask about one the database already enforces.

---

## 1. Put the database somewhere the team can reach

The bundled `docker-compose.yml` binds to `127.0.0.1` deliberately — a laptop
default that cannot be reached from anywhere else. For a team, use the `team`
profile, which binds to all interfaces and **requires TLS**:

```bash
export POSTGRES_PASSWORD="$(openssl rand -hex 24)"
docker compose --profile team up -d
```

Generate a certificate first (self-signed is fine on a private network; use a real
one if the host is exposed):

```bash
mkdir -p certs && openssl req -new -x509 -days 825 -nodes \
  -out certs/server.crt -keyout certs/server.key \
  -subj "/CN=lac.your-domain.internal"
chmod 600 certs/server.key && chown 999:999 certs/server.*   # the postgres uid in the image
```

> **Do not skip TLS.** Every member's DSN carries a password, and every task
> title and message body crosses the wire. Without TLS, anyone on the network
> path reads all of it and can lift a credential.

If you already run Postgres, you don't need Docker at all — point
`LAC_ADMIN_DSN` at it and continue.

## 2. Apply the schema

```bash
export LAC_ADMIN_DSN='postgres://postgres:PASSWORD@lac.your-domain.internal:5432/lac?sslmode=verify-full'
psql "$LAC_ADMIN_DSN" -f schema/core.sql
psql "$LAC_ADMIN_DSN" -f schema/team-mode.sql
bin/lac-admin check          # should report rls_tables=2, identity_triggers=4
```

`sslmode=verify-full` is the setting that actually checks the certificate.
`require` encrypts but accepts any certificate, so it does not stop an
interceptor — use it only while testing with self-signed certs.

## 3. Add people

```bash
bin/lac-admin adduser alice --perms research,docs --role researcher --owner alice
bin/lac-admin adduser bob   --perms backend,deploy --role backend-engineer --owner bob
```

Each prints a ready-to-use `LAC_DSN` containing a generated password. **Hand it
over privately** — it is a live database credential, not a username. Anyone
holding it can act as that member.

A member with no lanes can read everything and raise work, but cannot claim
anything. That is a reasonable starting point for a new teammate.

## 4. Add their agents

An agent is a member like any other, with narrower lanes. Give each one its own
role rather than sharing a person's — that is what makes the audit log readable
later.

```bash
bin/lac-admin adduser alice-claude  --perms research --role researcher --owner alice
bin/lac-admin adduser bob-cursor    --perms backend  --role backend-engineer --owner bob
```

Then in that agent's environment:

```bash
export LAC_DSN='postgres://alice-claude:…@lac.your-domain.internal:5432/lac?sslmode=verify-full'
```

For MCP clients, put the same DSN in the server's `env` block — see
[`../mcp/README.md`](../mcp/README.md).

## 5. Run the operators

The keeper and the drainer act across every lane and on other people's rows, so
they need an operator identity:

```bash
bin/lac-admin adduser keeper --perms '*' --admin --role ops
```

```cron
*/5  * * * * LAC_DSN='postgres://keeper:…@host:5432/lac?sslmode=verify-full' \
             LAC_ESCALATE_CMD='/usr/local/bin/notify-the-team' \
             /path/to/lacunari/tasks/lac-keeper.sh
```

> `--admin` grants membership in `lac_admin`, and the policies test that
> membership with `pg_has_role()`. It deliberately does **not** use the
> `BYPASSRLS` role attribute: Postgres never inherits role *attributes* through
> membership, only privileges, so an attribute-based operator would silently
> release nothing.

Set `LAC_ESCALATE_CMD` to something that reaches a human who is **not** at a
terminal. Without it, escalations go to the bus — which is the exact failure this
project exists to prevent.

## 6. Remove someone

```bash
bin/lac-admin revoke alice
```

Disables the login, drops the membership, **and terminates their live sessions**,
because `NOLOGIN` alone only stops new connections. Their messages and audit
history stay — revocation removes access, not evidence.

Also revoke every agent they own; agents have their own roles and are not
implicitly disabled with their human:

```bash
bin/lac-admin list          # find rows where owner = alice
bin/lac-admin revoke alice-claude
```

---

## Checking it actually works

Don't take the schema's word for it. From a member's DSN:

```bash
# should be refused — not their lane
LAC_DSN="$ALICE_DSN" ctask claim <a-deploy-task-id>

# should store 'alice' regardless of what you claim to be
LAC_DSN="$ALICE_DSN" LAC_NAME=someone-else csend "#general" "test"

# should error: new row violates row-level security policy
psql "$ALICE_DSN" -c "UPDATE lac_agents SET permissions='{*}' WHERE agent_name='alice';"

# should error: permission denied for table lac_audit
psql "$ALICE_DSN" -c "DELETE FROM lac_audit;"
```

Then read the log:

```bash
bin/lac-admin audit          # everyone, most recent first
bin/lac-admin audit alice    # one member
```

## What team mode still does not do

Be clear-eyed about the boundary you have bought:

- **Members can read everything.** Visibility is not restricted — every member
  sees every task and message. The boundary is on *writes*. If you need one team
  unable to read another's work, run two databases.
- **A member can still raise work in any lane.** Asking is not doing, and
  blocking it would make it impossible to hand work to a specialist.
- **A leaked DSN is a leaked identity**, exactly like a leaked password. Rotate
  with `lac-admin revoke` then `restore`, which issues a new password.
- **Operators are trusted.** Anyone with `--admin` can act on any lane and on
  anyone's rows. Grant it to the keeper, the drainer, and as few humans as
  possible.
- **The audit log records database writes**, not intent. It tells you that
  `bob-cursor` moved task #42 to blocked at 14:03. It cannot tell you why.
