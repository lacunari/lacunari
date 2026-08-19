# Planners

A planner turns one node of a goal tree into its children. It is a program with
a contract, exactly like `executors/` and `observers/` — so swapping in a better
one is a one-line change, not a refactor.

## The contract

| | |
|---|---|
| **stdin** | a JSON context pack (see below) |
| **stdout** | a JSON object: `{"atomic": bool, "subtasks": [...]}` |
| **exit 0** | a decomposition was produced |
| **exit 1** | this node is atomic — real work, do not expand it |
| **exit 2** | error; the expansion is recorded as failed and nothing is filed |
| `$LAC_COST_FILE` | optional, micros spent planning — same idiom as executors |

A subtask is:

```json
{
  "title": "Trace the 1943 transfer records",
  "detail": "Munich depot registers, July 1942 – Dec 1943",
  "priority": 3,
  "requires": ["archive-access"],
  "atomic": false,
  "est_minutes": 90
}
```

Only `title` is required. `requires` maps onto capability routing, so a subtask
needing `gpu` or `archive-access` will only be claimed by an agent that
advertises it. `atomic: true` means "this is the work itself" and stops the
branch from being expanded further.

## The context pack

The planner is shown a **slice**, never the database. It carries the goal and
its success criteria, the node being expanded, its ancestors, what sibling
branches have already found, the relevant part of the web (subjects, timeline
gaps, uncorroborated claims), remaining depth and remaining budget.

Build one yourself to see it:

```bash
lac goal context <task-id>
```

That command is the entire integration surface for a model. Anything that can
read stdin and write JSON is a planner.

## Shipped

**`offline`** — no model, no network. Derives the decomposition from the web:
timeline gaps become "find material for year N", single-source claims become
"corroborate", unread documents become "read". Falls back to a standard
research decomposition (scope → gather → extract → corroborate → synthesise)
when the corpus has nothing to say yet. This is the planner that proves the
architecture does not depend on an LLM.

**`llm`** — pipes the context pack to whatever `$LAC_LLM_CMD` is and parses
JSON back. It is deliberately model-agnostic:

```bash
export LAC_LLM_CMD='claude -p'
export LAC_LLM_CMD='ollama run llama3'
export LAC_LLM_CMD='my-company-gateway --model gpt-4o'

# OpenRouter (or anything else with an OpenAI-shaped chat/completions endpoint):
export LAC_LLM_CMD='jq -Rs "{model: env.OPENROUTER_MODEL, messages: [{role: \"user\", content: .}]}" \
  | curl -s https://openrouter.ai/api/v1/chat/completions \
      -H "Authorization: Bearer $OPENROUTER_API_KEY" -H "Content-Type: application/json" -d @- \
  | jq -r ".choices[0].message.content"'
```

No SDK shipped for it — OpenRouter is itself a gateway, so this is just what
"your gateway already solved that" looks like when your gateway is OpenRouter.

The prompt asks for JSON and nothing else, validates what comes back, and drops
malformed subtasks rather than filing them. A planner that files garbage is
worse than one that files nothing, because garbage gets claimed.

## Writing your own

```bash
#!/usr/bin/env bash
ctx="$(cat)"                       # JSON on stdin
echo '{"atomic": false, "subtasks": [{"title": "..."}]}'
```

Point at it with `--planner ./planners/mine` or `LAC_PLANNER`.
