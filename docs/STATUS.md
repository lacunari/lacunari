# Where the project stands

## Where it came from

This started as a coordination layer built to run several Claude and Cursor
sessions plus two humans against one Postgres, coordinating work across a
portfolio of small businesses. That first deployment logged **758 bus messages
from 33 distinct senders** in about a week, and **283 of them were the keeper
talking to itself** — which is what produced the deduplication and escalation
backoff now in the code.

Everything since has been built outward from that: a document library, an
offline research web, goal decomposition, and the versioning layer.

## What the design rests on

- **The task state machine.** Atomic claim, lease expiry, blocked-not-vanished.
  The most heavily exercised part of the system.
- **Content addressing.** Dedup, corroboration, and conflict-free merge all fall
  out of one decision — documents are keyed by hash — rather than being three
  features that have to agree with each other.
- **The exit-code gate.** `crule check X && do-thing` composes with anything.
  Probably the design idea most worth stealing.
- **Postgres does the enforcing.** Identity is the connected role, permissions
  are row-level security, and the audit log is append-only at the database. The
  CLI is a convenience, not the boundary.

## Verified

- 23 test suites on Postgres 14, 16 and 17 in CI; macOS, Ubuntu and Linux Mint.
- Schema applies cleanly and is idempotent — applied twice, second run a no-op.
- **SQL injection** through channel names, message bodies (including a
  dollar-quote escape that defeated an earlier `csend`), task titles, lane names
  and agent names. All stored as inert data.
- **Team-mode enforcement** asserted from a hostile client: a member cannot widen
  its own permissions, rewrite the audit log, become an operator, or spoof
  `LAC_NAME` — the server stamps the real role over it.
- **MCP** driven over stdio by a real client, including a correctly refused
  double-claim, with a CLI peer and an MCP peer on the same bus at once.
- Misconfiguration paths — no DSN, unreachable database, missing checkout — fail
  with specific messages, and policy evaluation with no reachable policy files
  returns REQUIRE-APPROVAL rather than silently allowing.

## Bugs worth knowing about, because they shaped the design

Every one of these passed the test suite at the time. They are all one species:
**something that fails while reporting success.**

1. **`lac-drain.sh` never ran on macOS/BSD.** It used `flock`, which does not
   exist there, and the failure silently aborted every invocation. Now an atomic
   `mkdir` lock with stale-PID recovery.
2. **The keeper mis-parsed every escalation for an unclaimed task.** Tab-separated
   fields read with a whitespace `IFS`, so bash collapsed the empty field and
   shifted every one after it. Now `0x1f`.
3. **Operators were silently powerless under row-level security.** The keeper was
   granted membership in a `BYPASSRLS` role — but Postgres never inherits role
   *attributes* through membership, only privileges. It connected fine and
   released nothing. Policies now test with `pg_has_role()`.
4. **The audit log attributed every entry to one role.** The trigger was
   `SECURITY DEFINER`, inside which `current_user` is the function owner rather
   than the caller. Now runs as invoker, with a trigger stamping `actor` so the
   INSERT grant cannot forge a name.
5. **`revoke` left live sessions running.** The termination query was malformed
   and silently failed, so a revoked member kept working until they happened to
   disconnect.
6. **A migration whose transaction aborted looked like a clean install**, because
   psql without `ON_ERROR_STOP=1` runs every statement, reports nothing and exits
   0. The suite then ran against a schema missing an entire layer.

That last one is why the release is gated on a soak rather than a green check,
and why `docs/` and `CONTRIBUTING.md` both carry the rule.

## Not yet exercised

- More than ~6 concurrent peers, or more than a few thousand tasks.
- Recovery from a database failover mid-claim.
- Windows, in any form.
- Multi-node draining. The drainer's lock is a local directory, so two drainers
  on *different machines* draining the *same lane* both hold it — the atomic
  claim still prevents duplicate work on a task, but the design assumes one
  drainer per lane. Advisory locks are the fix.

## Should you use it?

**Yes if** you run several agents across different tools and machines, you
already have a Postgres, and you want them to stop duplicating each other's work
and start escalating to you when they are stuck.

**No if** you want a managed platform, you need fan-out/fan-in or retries, you
cannot run Postgres, or you need hard isolation between mutually untrusted
agents.
