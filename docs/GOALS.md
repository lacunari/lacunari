# Goals: an objective, decomposed into claimable work

Everything else in Lacunari is bottom-up. You ingest, the web finds gaps, gaps
become tasks. That works when the archive suggests the work.

It does not work when you start from an **objective** — *establish what happened
to this painting*, *map every supplier exposed to this regulation*, *find the
wreck* — because nothing turns an objective into a tree of work that agents can
actually claim.

## Progressive elaboration, not a plan

The naive version asks a model to decompose the objective completely and files
the result. That fails for the reason every waterfall plan fails: **the
decomposition at depth 4 depends on what was learned at depth 2**, and at the
moment of planning nothing has been learned at all.

So a goal is expanded one frontier at a time. A leaf is decomposed when it is
reached, with the findings of its siblings and ancestors in hand.

That is not an optimisation. It is the only ordering in which the deeper
questions are answerable, and it is how large programmes are actually run.

Consequences, all deliberate:

- the tree is never "finished" — it is grown, and can be stopped anywhere
- every expansion is cheap and bounded, so a runaway costs one expansion
- a wrong branch is pruned before its subtree exists
- work starts before planning ends

```bash
lac goal add "Establish what happened to Portrait of a Young Man" \
  --criteria "A dated chain of custody from 1939 to 1945" \
  --criteria "Every link corroborated by two independent sources" \
  --depth 3 --budget 25.00

lac goal plan 1              # expand the frontier ONE level
lac goal plan 1 --rounds 3   # …a few levels, still bounded
lac goal tree 1
lac work                     # the fleet starts on it
```

## Kind: what "the natural next step" means

A research goal's default frontier — scope, gather, corroborate, synthesise —
is wrong for a goal about code or infrastructure, and a brand new goal has no
corpus yet for either planner to infer that from (§ [Grounding is the
point](#grounding-is-the-point), below, only works once there's a corpus to
ground in). `--kind` says which shape applies, once, up front:

```bash
lac goal add "GoldenEye 007 native tvOS port to 100%" \
  --criteria "boots on tvOS" --criteria "no regressions vs upstream" \
  --kind software

lac goal add "Migrate mail off the shared IP" --criteria "zero downtime" --kind ops
```

| kind | default frontier |
|---|---|
| `research` (default) | scope → gather sources → extract & index → corroborate → synthesise |
| `software` | reproduce → isolate the cause → fix → verify against the reproduction → regression-guard |
| `ops` | diagnose the current state → plan the change → execute → validate → document |

`kind` only shapes the *fallback* used once a node has nothing more specific to
say — `planners/offline` still reads `web.*`/`code.*` gap data first wherever
it exists, exactly as before. It's stored on the goal (`lac_goals.kind`), so
every round of `lac goal plan` sees it without repeating the flag. Get it
wrong at `add` time, or need to correct an older goal: `lac goal plan <id>
--kind software` updates it in place before planning.

```
○ Establish what happened to Portrait of a Young Man         |  1 |
  ○ Find Portrait of a Young Man material for 1943           |  3 | work
  ○ Corroborate Portrait of a Young Man from a second source |  4 | work
  ○ Find Hermann Goering material for 1943                   |  2 | work
```

Those subtasks were not invented. 1943 is the year genuinely missing from that
corpus, and those claims genuinely rest on one source. **No model was involved.**

## The root task *is* the goal

A goal hangs off an ordinary task, so every mechanism that already existed
applies with no special cases: `tree_path` rollups, subtree budgets, capability
routing, dependencies, `cboard`, the keeper reaping dead claims, `lac replay`.

A planned subtask is an ordinary task. That is the entire integration story —
nothing new had to be built to execute a roadmap, because the roadmap and the
execution engine were always the same database.

## Planners are programs

Decomposition follows the same contract as `executors/` and `observers/`:

| | |
|---|---|
| stdin | a JSON context pack |
| stdout | `{"atomic": bool, "subtasks": [...]}` |
| exit 0 / 1 / 2 | planned / this is real work / failed |

See [planners/README.md](../planners/README.md).

**`planners/offline`** needs no model and no network. It derives the
decomposition from the web: timeline gaps become "find material for year N",
single-source claims become "corroborate", unread documents become "read". It
exists to prove the architecture does not depend on an LLM.

**`planners/llm`** pipes the context pack to whatever you already use:

```bash
export LAC_LLM_CMD='claude -p'
export LAC_LLM_CMD='ollama run llama3'
export LAC_LLM_CMD='my-company-gateway --model gpt-4o'
```

No SDK, no vendor lock, no key handling in this project — your gateway already
solved that.

## Grounding is the point

A planner is shown a **slice**, never the database:

```bash
lac goal context <task-id>
```

The pack carries the goal and its criteria, the node being expanded, its
ancestors, its siblings, **what earlier branches already found**, remaining
depth, remaining budget, and the relevant part of the web — real timeline gaps,
real uncorroborated claims, real unread documents, real inventory counts.

This is what stops a model inventing sources it would like to exist. The prompt
says it plainly: *a gap in the context is a task to go and look, not a licence
to guess.*

## Findings compound

```bash
lac goal finding 1 "The 1943 registers were destroyed in transit" --doc <hash>
```

Findings go into the next context pack. Without them the fleet re-asks the same
question forever — and *with* them, each round of work makes the next round
better informed. That loop is the reason to build the web before the planner.

Two branches sometimes learn opposite things — that took a third agent and
hours to catch once, because nothing surfaced the disagreement:

```bash
lac goal finding 1 "the port never wired retrace at all" --contradicts 4
```

`lac goal status` lists it under unresolved contradictions until someone
settles it — `lac goal refute <id>` or `lac goal corroborate <id>` — which
also updates the finding's `confidence`, so a contradiction resolving is the
same fact whether you're reading `lac_findings` or `lac_v_goal_contradictions`.

## What stops a runaway

This is the part that matters if you are going to point it at something large.

- **Depth cap** (`--depth`, max 8) — a hard stop, verified by test.
- **Nodes per round** (`--max`, default 6) — one round is bounded work.
- **Budget checked *before* expanding.** A planner that discovers it is over
  budget by having already filed 400 tasks has not been stopped.
- **Malformed output is dropped, not filed.** Out-of-range priorities are
  clamped; junk subtasks are discarded. A planner that files garbage is worse
  than one that files nothing, because garbage gets claimed, costs money and
  wastes a person.
- **A planner failure is recorded, and files nothing.** A silent failure looks
  exactly like a goal with nothing to do.
- **`atomic` is permanent.** Real work is never re-decomposed.
- **Abandoning closes the open work**, or agents keep draining a tree nobody
  wants.

## Every roadmap is auditable

`lac_plans` records each expansion: which planner, what it was shown, what it
returned, how much was accepted.

```bash
lac goal status 1     # …includes "how this roadmap was reached"
```

Without that, a goal tree is a pile of tasks of unknown provenance and *"why is
the lac doing this?"* has no answer — which is disqualifying for research and
for anyone holding the budget.

## Progress means one specific thing

`pct_of_known_work` is progress over the work that **exists**, not over the
objective. Nothing here can know the latter, and a progress bar claiming to know
how close you are to *find the wreck* is a lie a budget holder would act on.

Similarly, `lac_goal_settle()` reports when all known work is done — it does
**not** decide the criteria are met. No query can judge that. A human closes the
goal.

## What this does not claim

This does not make a model competent at oncology, marine archaeology or law.

It makes decomposition **bounded, grounded in your corpus, auditable, resumable
and cheap to abandon**. The model is exactly as good as it was; the difference
is that its output lands as claimable work with a budget, a citation trail and a
kill switch, instead of as a wall of text.

That is a real difference, and it is the honest one.
