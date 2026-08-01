# Costs and budgets

Most agent tooling will happily spend your money and tell you nothing. This
records what each task cost, attributes it to a lane and an agent, and lets you
set a hard ceiling that stops work rather than exceeding it.

```bash
lac spend                          # today, by lane
lac spend --days 7 --by agent
lac spend --by task                # the expensive ones
lac spend --by model
lac spend budget lane:research 5.00
lac spend budget global 20.00
lac spend budget                   # what is set, spent, and left
```

## How cost gets recorded

Workers ask the executor for it. Before running a task, `lac work` sets
`LAC_COST_FILE`; if the executor writes a line there, the worker stores it:

```
<micros> <model> <input_tokens> <output_tokens>
```

`micros` is millionths of a dollar — `23400` is $0.0234. Money is kept as
integers on purpose; a float column eventually disagrees with itself.

`executors/claude-code` does this automatically: it runs with
`--output-format json`, takes `total_cost_usd` and `usage`, writes the cost line
and prints just the result text. Your own executor needs three lines:

```bash
# after the model call, if the worker asked for a figure
[ -n "${LAC_COST_FILE:-}" ] && \
  printf '%d %s %d %d\n' "$micros" "$model" "$in_tokens" "$out_tokens" > "$LAC_COST_FILE"
```

Reporting is optional. Without it everything still works; you just have no cost
data, and `lac spend` says so rather than showing a misleading zero.

## How budgets stop work

A budget is a row in `lac_budgets` scoped to `global`, `lane:<name>` or
`agent:<name>`. Workers check it **before claiming**, in the same statement that
claims — so a lane whose budget is spent simply has nothing claimable in it.

That means:

- **Nothing is half-run.** Work does not start and then die on a limit; it never
  starts. A task that was already running finishes.
- **Nothing is retried behind your back.** The task stays `open`. Raise the
  budget and the next worker takes it.
- **The most restrictive scope wins.** `global` $20 with `lane:research` $5 caps
  research at $5 and everything together at $20.

Budgets are per calendar day in the database's timezone, and reset at midnight.

```bash
lac spend budget lane:research 5.00   # cap it
lac spend budget lane:research off    # remove the cap
```

## Seeing where it went

```bash
lac spend --by task --days 7          # the 25 most expensive tasks
lac spend --by model                  # which model is eating the budget
lac spend --by day --days 30          # the trend
lac spend --by agent --json | jq .    # for a report
```

Because cost rows carry `task_id`, a task retried on three machines accrues all
three attempts — which is exactly what you want to see when a task is quietly
failing and being re-run.
