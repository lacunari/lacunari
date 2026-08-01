# Alternatives, and when to use them instead

This is a crowded space and most of it is better funded than this project. Here
is an honest map, so you can decide quickly whether to keep reading.

**Short version:** if your team already lives in Linear or Jira and is happy
putting code context in a vendor's cloud, use their agent integrations. They are
better resourced, better integrated, and someone else runs them. Lacunari is for
the case where that is not an option or not what you want.

## The landscape

### Issue trackers that grew agents — the real competition

**Linear + GitHub Copilot cloud agent** (GA July 2026), plus Devin and Factory
Droids through the same surface. Linear treats agents as workspace members: you
assign issues to them, add them to projects, @mention them alongside humans. The
agent opens a draft PR and streams progress back to the issue.

This is the closest thing to what Lacunari does, and for most teams it is the
right answer. Use it if you already pay for Linear, you are a GitHub shop, and
your work is issue-shaped.

**Use Lacunari instead if:** your code or task context cannot leave your
infrastructure; you want agents from vendors that aren't on an integration
allowlist; or you want a cron job and a shell script to be first-class peers
rather than needing an API integration written for them.

### Single-vendor session orchestration

**Claude Code Agent Teams** (experimental). A lead session spawns teammates that
share a task list, claim work with file locking, and message each other. Genuinely
good at what it does, and if you are one person parallelising one task on one
machine, it is a better tool than this one — it actually spawns agents, which
`cbuild` deliberately does not.

Its limits are structural rather than missing features: the team name derives
from a single session id, state lives under one user's `~/.claude/`, and the docs
state plainly that there is one team per session and it cannot be shared across
sessions. **Two people can never be in the same team.** It also has no lease or
reaper — the docs note that task status "can lag" and tell you to fix it by hand.

**They compose.** Agent Teams for "five agents on this problem right now on this
box"; Lacunari for "what needs doing across the estate this week, and who to
wake when it's stuck." Using both is a reasonable setup.

### Postgres job queues

**Absurd**, **pg_durable** (Microsoft), **River**, **Oban**, **Que**, and the
`SKIP LOCKED` pattern generally. Databricks' Lakebase writeup describes turning
"a pair of tables into a durable, concurrent, crash-resilient queue" with a
sweeper that re-enqueues expired leases — which is, precisely, this project's
keeper.

None of the queue mechanics here are novel. If all you need is durable background
jobs for one application, use a real queue library: they have better retries,
scheduling, and observability than this does.

**Use Lacunari instead if:** the workers are heterogeneous agents and humans
rather than instances of one application, and you need presence, messaging, and
escalation alongside the queue.

### Multi-agent frameworks

LangGraph, CrewAI, AutoGen, Temporal, and the rest. These give you workflow
semantics Lacunari deliberately lacks: dependencies, retries, fan-out/fan-in,
deterministic replay. If your problem is a graph, use a graph engine.

They generally assume one process, one language, and one vendor — which is the
assumption this project exists to avoid.

### Cross-vendor harness tools

OpenRig, Omnigent, Claudexor, BuildBetter. Mostly focused on sharing *context*
between agent harnesses and swapping between them, rather than on a durable
shared queue with atomic claiming. Worth a look if context-sharing is your actual
problem.

## What is actually different here

Three things, and only these three:

1. **Any process is a peer.** Not an integration allowlist. A shell script, a
   cron job, an MCP client, a human in `psql`, and a Claude Code session all
   participate the same way, because the interface is a command and an exit code.
2. **Self-hosted, no vendor in the coordination path.** Your task history, code
   context and messages stay in your Postgres.
3. **Escalation to a human who is not at a keyboard**, on a backoff, deliberately
   deduplicated. Most tools treat human-in-the-loop as a prompt in a session that
   dies with the session.

Everything else — the queue, the lease, the reaper, the bus — is well-trodden and
we make no claim to novelty. See [ARCHITECTURE.md](ARCHITECTURE.md).

## Don't use this if

- You need workflow semantics beyond dependencies — retries, fan-out/fan-in,
  conditional branching.
- You want a managed product with support and a UI someone else maintains.
- You can't or won't run Postgres.
- You need agents that mutually distrust each other to be isolated — team mode
  restricts *writes* by lane, but every member can read everything.
