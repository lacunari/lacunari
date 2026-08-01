# Maintaining, not just building

Everything else in Lacunari is a build queue: work is raised, claimed,
finished, gone. That is a DAG, and it terminates.

Maintenance does not terminate. The certificate expires again. The dependency
drifts again. The docs fall behind the code again. There is no "done".

## Why cron is the wrong shape

The usual answer is a scheduled job that creates a task every night. It fails in
a specific way: **it creates work whether or not anything is wrong.** Your queue
fills with no-ops, and a fleet that raises "check the certificate" every night
becomes indistinguishable from a fleet with nothing to do. People stop reading
it, which is the same failure as the keeper that sent 172 nags in a day.

## The shape that works

Declare the state you want. An observer reports the state that *is*. A differ
creates a task only where they disagree — and withdraws it when they agree
again.

```
desired ──┐
          ├──►  differ  ──►  a task, only if they differ
observed ─┘                  (withdrawn when they stop differing)
```

The queue becomes the *effector* of a control loop rather than a timer's dumping
ground. This is the same idea as a Kubernetes reconciliation loop, applied to
work instead of pods.

```bash
lac reconcile add cert-expiry \
  --component "api.example.com" \
  --intent    "the TLS certificate has more than 30 days left" \
  --observer  "$PWD/observers/tls-expiry api.example.com 30" \
  --every 3600 --priority 2

*/10 * * * *  LAC_DSN=... lac reconcile     # alongside the keeper
```

Now: when the certificate is fine, nothing exists. When it drifts, exactly one
task appears in the maintenance lane with the observed detail attached. However
often the loop runs, there is still exactly one. When someone renews the
certificate, the task **closes itself** — nobody has to remember to tidy up.

## Write intents, not instructions

The observer says whether something is true. The task says what to do about it,
and disappears when the observer stops complaining. So declare the *state*:

- ✅ *"the TLS certificate has more than 30 days left"*
- ❌ *"renew the TLS certificate"*

The first is observable and self-withdrawing. The second is a to-do that sits in
the queue forever after someone does the work by hand.

## The three answers an observer can give

| Exit | Meaning | Effect |
|---|---|---|
| 0 | compliant | any task this policy raised is **closed** |
| 1 | drift | a task is raised, **once** |
| 2 | unknown | nothing raised, and **nothing withdrawn** |

Exit 2 carries real weight. If "I could not check" were treated as "it is fine",
one network blip would silently close every open maintenance task you have. When
in doubt, exit 2. See [`observers/README.md`](../observers/README.md).

## Guards against noise

- **One live task per policy**, enforced by a unique index — not by the differ
  remembering. Any number of nodes can run `lac reconcile` concurrently.
- **A cooldown** (default 15 min) after a task closes, so a flapping observer
  cannot produce a task storm. The output distinguishes "already raised" from
  "in cooldown", because those send you looking in different places.
- **Observer timeouts** count as unknown, not as drift.

## Maintaining the whole, not just the pieces

A policy can file its drift under a department with `--under <task-id>`, so
maintenance work rolls up beside feature work in `lac task tree` and counts
against that subtree's budget. A component-level policy watches one service; a
portfolio-level policy watches an invariant across all of them. Same primitive,
different scope.

```bash
# every repo in the portfolio should have been touched this quarter
for r in ~/src/*/; do
  lac reconcile add "fresh-$(basename "$r")" \
    --component "$(basename "$r")" \
    --intent "this repository has a commit in the last 90 days" \
    --observer "$PWD/observers/git-freshness $r 90" \
    --every 86400 --under 7
done
```

## What this does not do

- **It does not fix anything.** It raises accurate, self-closing work. Something
  still has to do it — a worker with an executor, or a person.
- **It is not monitoring.** Use your monitoring for pages and dashboards; this is
  for drift that deserves *work*, not an alert.
- **Observers must be cheap and read-only.** They run on a schedule. Side effects
  in an observer are how you get a loop that fights itself.
