# The UI

A browser view of the fleet and the corpus. Optional — the core has no daemon
and this does not change that. Nothing else in Lacunari knows this directory
exists.

```bash
# once
psql "$LAC_DSN" -v pw="$(openssl rand -hex 16)" -f schema/http-api.sql

# every time
LAC_HTTP_DSN='postgres://lac_authenticator:PW@localhost:5432/lac' \
  postgrest ui/postgrest.conf &          # the API, on :3000
ui/lac-sse                                # the UI + live updates, on :8808
```

Then open <http://127.0.0.1:8808>.

## Why there is almost no code here

The API is [PostgREST](https://postgrest.org). It reads the schema and serves
every `lac_v_*` view over HTTP, so there is no endpoint layer to write and none
to keep in sync. A new panel is a `SELECT`, not a route.

More importantly, **authorisation stays in the database**. PostgREST runs each
request as a Postgres role and lets RLS decide what that role can see, which is
the same mechanism `lac` uses on the command line. Alice sees the same rows in
the browser that she sees in her terminal, because it is the same policy — not a
second permission system written in JavaScript that drifts out of agreement with
the first one.

That is also why `docs/INTEGRATING.md` told you to build against the views: this
UI is just the first consumer of a contract that already existed.

## The pieces

| | |
|---|---|
| `schema/http-api.sql` | `lac_authenticator` (connects, owns nothing) and `lac_anon` (reads views). Not a numbered migration — it never auto-applies. |
| `postgrest.conf` | which database, as whom, on what port. Every actual permission is in the SQL. |
| `lac-sse` | serves `index.html`, proxies `/api/*` to PostgREST, and turns `LISTEN lac_update` into an `EventSource` stream. Python standard library only. |
| `index.html` | the whole UI. No build step, no `node_modules`, no framework. |

`lac-sse` proxies the API so the browser talks to one origin. That is not for
throughput — it exists so there is no CORS configuration to get wrong.

## Live updates

`schema/core.sql` already fires `pg_notify('lac_update', 'table:id')` on every
change, and `cboard` already consumes it. `lac-sse` republishes the same signal
as Server-Sent Events.

Payloads carry ids, never content, because `pg_notify` caps at 8000 bytes. So
the browser's only sane reaction is to refetch what it is showing — which
conveniently means a dropped event costs you a stale second, not a wrong screen.
Events are coalesced over 300ms, because a batch insert fires one per row.

If the database goes away the stream says so and the indicator goes red. A
dashboard that quietly stops updating is worse than one that admits it is stale.

## Before you expose this

`db-anon-role = lac_anon` means **anyone who can reach the port can read your
board, your costs and your library metadata.** That is fine bound to localhost
and wrong on a network.

For anything shared: set `db-anon-role` to a role with no grants, set
`jwt-secret`, and issue tokens whose `role` claim is the member's real Postgres
role from [team mode](../docs/TEAM.md). Then the API enforces exactly what the
CLI enforces, including the audit trail, and `lac-sse` goes behind a real
reverse proxy that terminates TLS.

## Where this goes next

Deliberately small, so the architecture can be judged before more is built on
it. The obvious next screens, in order of how much they'd prove:

- **The research graph** — subjects and co-occurrence edges rendered with
  [Sigma.js](https://www.sigmajs.org/) (MIT, WebGL, comfortable at thousands of
  nodes). `lac_v_subject_years` and the subject-link tables are already there.
- **Reading documents** — [PDF.js](https://mozilla.github.io/pdf.js/) against
  the content-addressed store, so a hit in search opens the actual scan.
- **Goal trees** — `lac_v_frontier` and `lac_v_tree` as an expandable roadmap.
- **Changes and lines** — `lac_v_changes`, `lac_v_line_drift`.

If this file ever needs a bundler to stay readable, that is the moment to move
to SvelteKit (MIT) — and not before. The API does not change either way, which
is the point of putting it in the database.
