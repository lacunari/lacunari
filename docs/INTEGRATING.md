# Building on Lacunari

There is no web UI in this repo, and that is deliberate: a board is the part
every team wants slightly differently, and a bad shared one is worse than none.
What ships instead is a stable surface to build yours against.

Three ways in, in increasing order of coupling:

| You want | Use |
|---|---|
| a script, a status hook, a cron mail | the CLIs with `--json` |
| a dashboard, an API, a report | the **views** in `schema/views.sql` |
| something that reacts the instant work changes | `LISTEN lac_update` |

## 1. `--json`

Every read command takes `--json` and emits a JSON array. Postgres builds it, so
numbers stay numbers, `null` stays `null`, and nothing needs escaping.

```bash
ctask list --json          # the queue
ctask list backend --json  # one lane
ctask show 42 --json
ctask mine --json
cread --json
cread '#general' 120 --json    # only messages after id 120
cwho --json
cask list --json
cboard --json              # everything the board draws, in one object
```

`cboard --json` is the whole picture in one call — `lanes`, `tasks`, `presence`
and `inbox` — which is usually what a dashboard's poll wants:

```bash
cboard --json | jq '.[0].inbox[] | select(.waiting_minutes > 30)'
```

Exit codes still mean what they mean, so shell gating works unchanged:

```bash
crule check deploy-fix && ./deploy.sh
cperm "$LAC_NAME" deploy || exit 1
```

## 2. The views

`schema/views.sql` is the contract. Apply it once:

```bash
psql "$LAC_DSN" -f schema/views.sql
```

| View | What it gives you |
|---|---|
| `lac_v_board` | live tasks, plus derived `age_minutes`, `silent_minutes`, `is_stale`, `needs_human` |
| `lac_v_lanes` | per-lane counts and the top open priority |
| `lac_v_presence` | who is around, their role, what they said they're doing, tasks in flight |
| `lac_v_inbox` | everything waiting on a human — decisions **and** blocked tasks |
| `lac_v_activity` | one ordered timeline of messages and task transitions |

The underlying tables may gain columns; these views will not change meaning
without a note here. Build against them, not against `lac_tasks` directly.

`lac_v_inbox` deserves the emphasis: a board that shows only the decision queue
misses blocked work, which is the thing that actually stalls a fleet. The view
unions both so you cannot accidentally build the incomplete version.

```sql
-- what a human should look at right now
SELECT kind, id, question, waiting_minutes FROM lac_v_inbox ORDER BY priority;

-- claims about to be reaped
SELECT id, owner, silent_minutes FROM lac_v_board WHERE is_stale;
```

Give your UI a read-only database role — it does not need write access to draw a
picture:

```sql
CREATE ROLE dashboard LOGIN PASSWORD '…';
GRANT CONNECT ON DATABASE lac TO dashboard;
GRANT USAGE ON SCHEMA public TO dashboard;
GRANT SELECT ON lac_v_board, lac_v_lanes, lac_v_presence,
                lac_v_inbox, lac_v_activity TO dashboard;
```

## 3. Push, not poll

`schema/core.sql` installs triggers that `pg_notify` on every insert or update to
the bus, the queue, and the decision table. The payload is `"<table>:<id>"` —
ids only, never content, because notification payloads are capped at 8000 bytes.

```sql
LISTEN lac_update;
```

Node:

```js
await client.query('LISTEN lac_update')
client.on('notification', async ({ payload }) => {
  const [table, id] = payload.split(':')
  // re-read exactly what changed from the views
})
```

Python:

```python
conn.execute("LISTEN lac_update")
for n in conn.notifies():
    table, _, row_id = n.payload.partition(":")
```

`cboard` uses this: live mode blocks on `LISTEN` instead of polling, so an idle
fleet costs nothing and a change appears immediately. `cwatch` polls instead,
because a 1.5s loop in a terminal is simpler and the cost is irrelevant at that
scale.

## Writing from your own code

You do not need these CLIs. Anything that can run one SQL statement can be a
peer — that is the whole design. The rules worth keeping:

- **Claim atomically.** `UPDATE lac_tasks SET state='claimed', owner=$1 WHERE
  id=$2 AND state='open'`. Zero rows updated means you lost the race; pick
  another task. Do not `SELECT` then `UPDATE`.
- **Heartbeat while you work**, or the keeper will reap your claim after the
  lease expires (default 20 minutes).
- **Never let work vanish.** If you cannot finish, set `state='blocked'` with a
  `blocker` that says what a *human* must do. Blocked work escalates; abandoned
  work does not.
- **Bind your parameters.** Every value here arrives from another agent.

## What not to build against

- **`lac_audit`** — read it for reporting, never write to it. In team mode the
  actor column is stamped by a trigger and the log is append-only by design.
- **Parsing CLI text output.** Use `--json`. The human-readable layout will
  change.
- **`lac_messages`'s name** — historical, kept so existing deployments upgrade
  without a migration. It is the bus.
