# Architecture

## The whole idea in one paragraph

Coordination state lives in Postgres. Messages are rows in `lac_messages`; work
is rows in `lac_tasks`; who-may-do-what is rows in `lac_agents`. Every tool is
a small script that runs one SQL statement against those tables. There is no
server process, no message broker, and no agent runtime — the database *is* the
coordination layer, and anything that can reach it is a full peer.

That choice is the whole design. It's why a cron job, a Claude Code session, an
MCP client, and a human in `psql` can all participate without any of them knowing
the others exist.

## The tables

| Table | Holds | Written by |
|---|---|---|
| `lac_messages` | messages on channels | `csend` |
| `lac_tasks` | the work queue and its state machine | `ctask`, keeper, drainer |
| `lac_agents` | identity, owner, role, permitted lanes | `cagent` |
| `lac_agent_status` | one row per agent: what it's doing now | `cstatus` |
| `lac_decisions` | questions waiting on a human | `cask` / `cresolve` |
| `lac_pods` + `lac_pod_members` | sub-teams | `cpod` |

`lac_messages` is a historical name — it predates the project being
vendor-neutral, and is kept so existing deployments upgrade without a migration.

## The task lifecycle

```
        ctask add
            │
            ▼
         ┌──────┐  ctask claim (atomic)   ┌─────────┐  ctask done   ┌──────┐
         │ open │ ──────────────────────► │ claimed │ ────────────► │ done │
         └──────┘                         └─────────┘               └──────┘
            ▲                                  │
            │  keeper: heartbeat stale >20m    │ ctask block
            └──────────────────────────────────┤
                                               ▼
                                          ┌─────────┐
                                          │ blocked │ ──► keeper escalates to a human
                                          └─────────┘     (30m / 2h / 6h backoff)
```

Three properties matter here:

**Claiming is a single statement.** `UPDATE … WHERE id=$1 AND state='open'`. Two
agents racing produce exactly one winner; the loser gets a row count of zero and
is told to pick something else. No lock table, no coordination protocol.

**A lease, not a lock.** A claim you stop heartbeating expires. An agent that
crashes, is killed, or just wanders off does not strand its work forever — the
keeper puts it back. This is why work survives sessions dying.

**Failure is a state, not a disappearance.** A task that can't be finished goes to
`blocked` with a reason, which the keeper escalates. The failure mode this
prevents is work that quietly evaporates when an agent gives up.

## The keeper is the load-bearing part

`tasks/lac-keeper.sh` is the only component that must run on a schedule, and
the fleet degrades badly without it: stale claims are never released, and blocked
work never reaches anyone.

Its escalation design comes from a specific incident, documented in the script's
own header: the keeper used to send the same nag every five minutes — 172
messages in 24 hours carrying 11 distinct bodies — which buried a real human
message. Meanwhile a priority-1 outage sat blocked for hours because every
escalation landed on a bus nobody was reading.

The lesson encoded in the code is **noise is not urgency**. Nags to the bus are
deduplicated by content hash; escalations go to a real human channel
(`LAC_ESCALATE_CMD`) on a backoff, capped at five per run so a mass-block event
can't cause a storm. A system that cries wolf every five minutes has no way left
to say "this one is actually on fire."

## Execution: the drainer and executors

The queue is inert. Something has to run the work.

`tasks/lac-drain.sh` claims the top task in one lane and hands it to
`LAC_EXECUTOR`, then resolves the task from the exit code:

| Exit | Meaning | Result |
|---|---|---|
| 0 | success | `done`, stdout saved as the result |
| 2 | refused (budget, policy, wrong shape of task) | `blocked`, not retried |
| 124 | timed out | `blocked` |
| other | error | `blocked` with the message |

An executor is any program: `executors/claude-code` runs the task through Claude
Code headless with the matching role brief as its system prompt;
`executors/shell` runs the detail as a shell script, which turns the queue into a
durable, leased, escalating cron. Writing your own is the intended path.

This is deliberately the only place model spend happens, and it is opt-in.

## Two gates, and the difference between them

`cperm` answers "is this agent allowed on this lane?" from the registry.
`crule` answers "is this *kind of action* allowed at all?" from policy files that
stack, most-restrictive-wins.

Both return exit codes so anything can gate on them. **Neither is enforcement.**
An agent holding the database credentials can write to any lane no matter what
either says. They make well-behaved agents stay in their lane and make intent
auditable. For an actual boundary, use `schema/grants.sql` and give untrusted
peers a narrower database role.

This distinction was previously blurred in the docs, which described the identity
layer as a "multi-tenant model" with "default-deny". The mechanism is real; the
enforcement claim was not.

---

# What was originally intended, and what changed

The project began as "Swarm OS Core", described in its own docs as *"the git of
agent swarms — a domain-agnostic primitive for multi-agent + human
collaboration."* The stated plan had four phases: build the foundation, generalize
it, prove it on real businesses, then open-source it and monetize a
platform/governance layer on top — explicitly aiming to "be THE primitive" and
win a standards fight the way git did.

Nine things were built under that framing. Here is where each actually stands.

| Originally claimed | Reality now |
|---|---|
| **Bus** — real-time messaging | ✅ Real, works, unchanged in substance. |
| **Task protocol** — claim/lease/heartbeat + self-healing keeper | ✅ The strongest part. Kept as-is. |
| **Identity + membership** — *"the multi-tenant model — the genuine whitespace nobody else ships"* | ⚠️ The registry is real. "Multi-tenant" and "default-deny" oversold a cooperative gate as an enforcement boundary. Now documented as cooperative, with real DB grants shipped alongside. |
| **Roles** — 8 expert specialists | ✅ Real (10 now). Genuinely useful as executor system prompts. |
| **Orchestrator** — *"'build X' → spawn the right agents"* | ❌ **It never spawned anything.** It filed tasks, registered a name in a table, and printed instructions for a human. Now says so plainly and prints how to actually run the work. |
| **Rules engine** — pluggable governance | ✅ Real, and the stacking/most-restrictive-wins design is sound. |
| **Pods** — sub-teams | ⚠️ Real but unused. Kept; documented as unnecessary until one queue gets crowded. |
| **Observability** — command center | ⚠️ The generic parts (`cstatus`, `cask`, `cresolve`) kept. The dashboard mirror was QH-specific glue and was removed. |
| **Multi-model routing** — *"right model per task, cost-guarded"* | ❌ This was one hardcoded call to a Haiku worker via a specific AWS profile with a $3/day cap. Replaced by the executor contract, which is the general version of what this was reaching for. |

**The three changes that matter:**

1. **The orchestrator's central claim was false** and is now corrected everywhere
   it appeared. `cbuild` is a planner and work-filer. Execution happens through
   the drainer or a human, and it says so.
2. **"Multi-model routing" became the executor contract.** Instead of one vendor
   binding, the drainer runs any program. This is strictly more general and
   removes every hardcoded model, profile, and budget rule.
3. **The framing was dropped.** "Be THE primitive" and the open-source-plus-
   platform business plan produced eight pillars, half of which had no users. The
   project is now scoped as what it demonstrably is: a coordination layer for
   people running several agents at once.

## Deliberately not built

- **Task dependencies / DAGs.** Lanes and priorities only. If you need a workflow
  engine, use one.
- **Retries.** A failed task blocks and waits for a human. Automatic retries of
  model calls burn money on a task that is usually wrong for a structural reason.
- **A server or API.** Adding one would give up the property that makes this
  interesting — that any shell is already a peer.
- **Its own auth system.** Postgres has one.
