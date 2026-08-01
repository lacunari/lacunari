# Observers

An observer answers one question about one component: **is the declared state
true right now?** It is any program.

```
exit 0   compliant   nothing to do. Any task this policy raised is CLOSED.
exit 1   drift       stdout says what is wrong. A task is raised, once.
exit 2   unknown     could not tell. Nothing raised, and NOTHING WITHDRAWN.
```

Exit 2 is not a nicety. Treating "I could not check" as "it is fine" would
silently close every open maintenance task the moment a network blip stopped the
observer reaching anything. If you are unsure, exit 2.

The observer receives `LAC_COMPONENT` and `LAC_POLICY` in its environment.
Keep it fast and read-only — it runs on a schedule and must not have side
effects. Fixing the drift is the *task's* job, not the observer's.

## Registering one

```bash
lac reconcile add cert-expiry \
  --component "api.example.com" \
  --intent    "the TLS certificate has more than 30 days left" \
  --observer  "$PWD/observers/tls-expiry api.example.com 30" \
  --every 3600 --priority 2 --under 41
```

`--under` files any drift under a department, so it rolls up with the rest of
that subsystem's work.

## What ships here

| Observer | Asks |
|---|---|
| `tls-expiry` | does this host's certificate have N+ days left? |
| `http-health` | does this URL return the status it should? |
| `git-freshness` | has this repo been committed to in the last N days? |
| `disk-space` | is this filesystem below N% used? |

They are deliberately small — the point is the shape, not the coverage. Most
useful observers are three lines wrapping a command you already run by hand.

## Writing your own

```bash
#!/usr/bin/env bash
# Is the staging database schema in sync with the migrations directory?
set -u
PENDING="$(cd /srv/app && ./manage.py showmigrations --plan 2>/dev/null | grep -c '^\[ \]')" || exit 2
[ -z "$PENDING" ] && exit 2                       # could not tell → unknown
[ "$PENDING" -eq 0 ] && exit 0                    # in sync
echo "$PENDING migration(s) not applied to staging"
exit 1
```

Note the two separate `exit 2` paths: the command failing and the command
returning nothing are both "I don't know", and neither should close a task.

## The invariant to keep in mind

The observer says whether something is true. The **task** says what to do about
it, and closes by itself when the observer stops complaining. So write the
intent as the state you want, not as an instruction:

- good: *"the TLS certificate has more than 30 days left"*
- bad: *"renew the TLS certificate"*

The first can be observed and will withdraw itself. The second is a to-do item
that will sit in the queue forever after someone does it manually.
