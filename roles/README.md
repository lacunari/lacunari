# Lacunari — Role Registry

The **role registry** is the library of expert specialist definitions the orchestrator uses to
spin up the *right* agent for a task. It is the **ROLE + SPAWN** pillar of the Lacunari
a role is a reusable specialist — an expert
system prompt + a model tier + a tool/access profile + a lane + a definition-of-done. Adopt the
the repo and you inherit a working specialist team; `cbuild` turns "build X" into the right
agents by reading this directory.

**Domain-agnostic by design.** These roles describe *how good engineering work gets done*, not
what any particular business builds. No app logic, brand names, or private data belong here.
You extend this set by adding **your own**
roles in the same format and by injecting governance through the **rules-engine hooks** — never
by editing these general roles.

## What's in the registry

| Role | Model | Lane | In one line |
|------|-------|------|-------------|
| `coordinator` | opus | coordination | Decomposes goals into tasks, dispatches specialists, unblocks the fleet. Delegates — does not code. |
| `a-team` | sonnet | ops | Lane-jumping generalist / owner of last resort: takes unowned, no-lane, and cross-lane work. **May claim ANY lane.** |
| `backend-engineer` | sonnet | backend | Server-side: APIs, services, data, integrations, jobs, reliability. |
| `frontend-engineer` | sonnet | frontend | UI: components, state, styling, accessibility, client performance. |
| `code-reviewer` | opus | review | Finds the bug before it ships; delivers a verdict, never edits the code. |
| `researcher` | sonnet | research | Turns open questions into cited, verified, decision-grade answers. |
| `qa-verifier` | sonnet | qa | Proves software works (and fails) end-to-end, with reproducible evidence. |
| `devops` | sonnet | devops | Committed code → healthy production: deploy, IaC, observability, incidents. |
| `technical-writer` | fable | docs | Makes systems understandable; docs verified against the live system. |

## File format

Each role is one `<role>.md` file with two parts:

**1. YAML frontmatter** — the machine-readable dispatch record the orchestrator parses:

```yaml
---
name: backend-engineer          # role id (matches the filename)
model: sonnet                   # default tier: haiku | sonnet | opus | fable
lane: backend                   # default ctask lane_tag for this role's work
description: Server-side ...     # one line; used for role → task matching
tools: [bus, tasks, git, shell, runtime, db-dev, test-runners]
escalate_to: opus               # tier to bump up to for hard/high-stakes work ("-" if none)
downshift_to: haiku             # tier to drop to for mechanical work ("-" if none)
---
```

**2. Markdown body** — the human- and agent-readable definition, in five sections:

- **Expert System Prompt** — the professionally written prompt for that specialty, grounded in how this system works. Every prompt makes the agent adhere to `docs/ARCHITECTURE.md` + the
  **Autonomy Charter**, use the bus (`csend`/`cread`/`cwho`) and task protocol (`ctask`), and
  treat the baseline **Definition of Done = verified live + recorded on the task + git commit**.
- **Model Tier** — the chosen tier + the rationale, including when to escalate/downshift.
- **Tools & Access** — the least-privilege capability profile.
- **Lane** — the default `ctask` lane_tag.
- **Definition of Done** — the role-specific DoD (a specialization of the baseline).

## How the orchestrator consumes it

The registry is the **porcelain** the orchestrator (`P2` task: *orchestrator/spawner*) reads.
The role → spawn contract is:

```
role name ─▶ crole show <role> ─▶ parse:
   system prompt  = the "Expert System Prompt" body
   model          = frontmatter.model   (apply escalate_to / downshift_to per task difficulty)
   tools          = frontmatter.tools   (the sandbox / permission profile to grant)
   lane           = frontmatter.lane     (default ctask lane_tag)
   ▼
spawn an agent with:
   • CLAUDE_NAME = a stable identity for this worker (attribution on bus + tasks)
   • system prompt = the role's Expert System Prompt (+ the specific task detail appended)
   • model        = the resolved tier
   • tools/access = the role's profile, enforced by the rules-engine hooks
   ▼
the spawned agent:  ctask claim <id> → beat while working → meet the role DoD → git commit → ctask done
```

Concretely, a spawner can read the dispatch fields with the `crole` CLI:

```bash
crole get backend-engineer model      # -> sonnet
crole get backend-engineer lane       # -> backend
crole get backend-engineer tools      # -> [bus, tasks, git, shell, runtime, db-dev, test-runners]
crole show backend-engineer           # -> full definition (inject the body as the system prompt)
```

**Model routing is cost-guarded.** The `model` field is the default; the orchestrator (or the
coordinator) may apply `escalate_to` for hard/high-stakes tasks or `downshift_to` for mechanical
ones — right model per task, cheapest that does the job well.

## How this fits the rest of the system

- **Identity + membership** — a role is one facet of an agent's identity. The identity model keys
  agents by user / license / **role** / permissions; the registry supplies the *role* definitions
  that model references.
- **Rules engine (hooks)** — the `tools`/access profile here is the *requested* capability set;
  the rules engine is what actually **enforces** it (and layers on a domain's policy — HIPAA,
  budget caps, consent, etc.). The registry declares; the hooks govern.
- **Task protocol + bus** — every role is defined to work through `ctask` and `csend`, so any
  spawned specialist is immediately a well-behaved citizen of the fleet.
- **Observability** — because roles carry a `lane`, the command center can show queue depth,
  liveness, and standups per lane out of the box.

## Adding a role

Drop a new `<role>.md` into this directory following the format above:

1. Write an **expert** system prompt for the specialty, grounded in Lacunari (adherence to the
   architecture doc + Autonomy Charter, bus + task protocol, verified-live DoD). Make it reusable
   by anyone — no domain specifics.
2. Choose a **model tier** and justify it; set `escalate_to` / `downshift_to`.
3. Declare a least-privilege **tools/access** profile.
4. Assign a **lane** and a role-specific **Definition of Done**.
5. `crole list` will pick it up automatically. Commit it.

General specialists live here; specialists specific to your work live in your own
role set layered on top.

## CLI

```
crole list                 # table of roles (model · lane · description)
crole show <role>          # print a full role definition
crole get  <role> <field>  # print one frontmatter field (for the orchestrator)
crole path                 # print the roles directory
```

The registry directory defaults to `<repo>/roles` and can be overridden with `CROLE_DIR`.
